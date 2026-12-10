import Foundation

/// The common Experience input for Today, Detail and the morning summary.
struct WinterImpactsPresentation: Sendable {
    enum Impact: Equatable, Sendable {
        case disabled, offLocation, unavailable, expired
        case match(WSSISeverity), noMatchUnknownApplicability, noImpact
    }

    struct Product: Sendable {
        let product: WSSIProduct
        let impact: Impact
        let revision: WSSIAcceptedRevision?
        let validity: WSSIValidity
        let sourceStatus: WSSISourceStatus
        let pollHealth: WSSIPollHealth
        let coverage: WSSICoverage

        var severity: WSSISeverity? {
            if case .match(let severity) = impact { return severity }
            return nil
        }

        /// The accepted endpoints remain available even after expiry for source provenance.
        var sourceInterval: DateInterval? {
            revision.map { DateInterval(start: $0.validFrom, end: $0.validTo) }
        }

        var hasApplicableForecast: Bool {
            switch impact {
            case .match, .noMatchUnknownApplicability, .noImpact: true
            case .disabled, .offLocation, .unavailable, .expired: false
            }
        }

        var name: LocalizedStringResource {
            switch product {
            case .overallImpact: "Overall Impact"
            case .snowAmount: "Snow accumulation"
            case .snowLoad: "Snow load"
            case .iceAccumulation: "Ice accumulation"
            case .blowingSnow: "Blowing snow"
            }
        }

        var meaning: LocalizedStringResource? {
            switch product {
            case .overallImpact: severity?.meaning
            case .snowAmount: "Potential impacts from snowfall amounts and rates."
            case .snowLoad: "Potential impacts from the weight of snow on trees and structures."
            case .iceAccumulation: "Potential impacts from ice buildup and wind."
            case .blowingSnow: "Potential impacts from reduced visibility and drifting snow."
            }
        }

        var detailClassification: LocalizedStringResource {
            switch impact {
            case .disabled: "Winter Impacts is off"
            case .offLocation: "Unavailable for this location"
            case .unavailable: "Forecast unavailable"
            case .expired: "Forecast period ended"
            case .noMatchUnknownApplicability: "Impact unknown"
            case .noImpact: "No Impact"
            case .match(let severity): severity.classification
            }
        }

        var sourceInterpretation: LocalizedStringResource? {
            switch impact {
            case .noImpact: "The published forecast indicates no local impact for this window."
            case .noMatchUnknownApplicability: "Forecast applicability is uncertain at this location."
            default: nil
            }
        }

        fileprivate var impactRank: Int {
            if let severity { return severity.rank + 2 }
            return impact == .noImpact ? 1 : 0
        }
    }

    struct Day: Sendable {
        let number: Int
        let overall: Product
        let components: [Product]

        /// The rail describes Overall when it applies, otherwise the earliest affected component.
        var railProduct: Product? {
            if overall.severity != nil { return overall }
            return components.compactMap { product -> (product: Product, start: Date)? in
                guard product.severity != nil, let start = product.revision?.validFrom else { return nil }
                return (product, start)
            }.min { $0.start < $1.start }?.product
        }

        var orderedComponents: [Product] {
            // Swift's stable sort preserves the source product order for equal ranks.
            components.sorted { $0.impactRank > $1.impactRank }
        }

        var railComponents: [Product] {
            guard let window = railProduct?.sourceInterval else { return [] }
            let matching = orderedComponents.filter { $0.severity != nil && $0.sourceInterval == window }
            let minorOrHigher = matching.filter { $0.severity != .winterWeatherArea }
            return minorOrHigher.isEmpty ? matching : minorOrHigher
        }

        var hasComponentOnlyRelevance: Bool { overall.severity == nil && railProduct != nil }

        var railHeadline: LocalizedStringResource? {
            hasComponentOnlyRelevance ? "Winter Impacts Possible" : overall.severity?.headline
        }

        var hasConflictingNoImpact: Bool { overall.impact == .noImpact && hasComponentOnlyRelevance }

        var hasPeriodAlignedNoImpactConflict: Bool {
            hasConflictingNoImpact && overall.sourceInterval == railProduct?.sourceInterval
        }

        func requiresComponentSeverity(_ component: Product) -> Bool {
            hasComponentOnlyRelevance || component.impactRank > overall.impactRank
        }

        private var hasApplicableComponent: Bool { components.contains(where: \.hasApplicableForecast) }

        fileprivate var outlookTimingProduct: Product? {
            if let product = detailTimingProduct, product.hasApplicableForecast { return product }
            return outlookTimingProductForComponents
        }

        private var outlookTimingProductForComponents: Product? {
            components.filter(\.hasApplicableForecast).min {
                ($0.revision?.validFrom ?? .distantFuture) < ($1.revision?.validFrom ?? .distantFuture)
            }
        }

        fileprivate var detailPeriodEnded: Bool {
            guard !hasApplicableComponent else { return false }
            if overall.impact == .expired { return true }
            guard overall.impact == .unavailable else { return false }
            let knownComponents = components.filter { $0.revision != nil }
            return !knownComponents.isEmpty && knownComponents.allSatisfy { $0.impact == .expired }
        }

        var detailHeadline: LocalizedStringResource {
            if let headline = railHeadline { return headline }
            if detailPeriodEnded { return "Forecast period ended" }
            if hasApplicableComponent && !overall.hasApplicableForecast { return "Overall Forecast Unavailable" }
            switch overall.impact {
            case .unavailable: return "Forecast Unavailable"
            default: return overall.detailClassification
            }
        }

        var detailOutlookClassification: LocalizedStringResource {
            if hasComponentOnlyRelevance || detailPeriodEnded { return detailHeadline }
            if hasApplicableComponent && !overall.hasApplicableForecast {
                return components.contains { $0.impact == .noMatchUnknownApplicability }
                    ? "Impact unknown" : "Overall forecast unavailable"
            }
            return overall.detailClassification
        }

        var detailExplanation: LocalizedStringResource? {
            if hasConflictingNoImpact {
                if hasPeriodAlignedNoImpactConflict {
                    return "Overall indicates No Impact for this window. Individual component forecasts indicate possible impacts."
                }
                return "Overall indicates No Impact for a different forecast window. Individual component forecasts indicate possible impacts."
            }
            if hasComponentOnlyRelevance {
                switch overall.impact {
                case .noMatchUnknownApplicability:
                    return "Individual winter hazards are forecast. Overall forecast applicability is uncertain at this location."
                case .expired:
                    return "Individual winter hazards are forecast. The Overall forecast period ended."
                default:
                    return "Individual winter hazards are forecast. An Overall impact level is unavailable."
                }
            }
            if hasApplicableComponent && !overall.hasApplicableForecast {
                return overall.impact == .expired
                    ? "The Overall forecast period ended. Component forecasts are still available."
                    : "Component forecasts are available."
            }
            return overall.sourceInterpretation ?? overall.meaning
        }

        var detailOverallWindow: DateInterval? {
            switch overall.impact {
            case .match, .noImpact, .noMatchUnknownApplicability, .expired: overall.sourceInterval
            case .disabled, .offLocation, .unavailable: nil
            }
        }

        var detailTimingProduct: Product? {
            if hasComponentOnlyRelevance { return railProduct }
            if !overall.hasApplicableForecast && hasApplicableComponent { return outlookTimingProductForComponents }
            if detailOverallWindow != nil { return overall }
            return nil
        }

        func detailComponentWindow(_ component: Product) -> DateInterval? {
            guard let interval = component.sourceInterval,
                  interval != detailTimingProduct?.sourceInterval else { return nil }
            return interval
        }

        func componentHasHigherImpact(_ component: Product) -> Bool {
            guard let overallSeverity = overall.severity, let severity = component.severity,
                  component.sourceInterval == detailOverallWindow else { return false }
            return severity.rank > overallSeverity.rank
        }

        fileprivate var heroSeverity: WSSISeverity? {
            switch (number, overall.severity) {
            case (1, .moderate), (1...2, .major), (1...2, .extreme): overall.severity
            default: nil
            }
        }

        fileprivate var morningSeverity: WSSISeverity? {
            switch overall.severity {
            case .minor, .moderate, .major, .extreme: overall.severity
            default: nil
            }
        }
    }

    let days: [Day]
    let location: WSSIAcceptedAssessment.Location?
    let refreshStatus: WSSIAcceptedAssessment.RefreshStatus?
    let isHistorical: Bool

    var heroDay: Day? { isHistorical ? nil : strongest { $0.heroSeverity } }
    var morningDay: Day? { isHistorical ? nil : strongest { $0.morningSeverity } }

    /// The caller resolves hero precedence against alerts and other forecasts.
    func railDay(winterOwnsHero: Bool) -> Day? {
        if winterOwnsHero, let heroDay { return heroDay }
        return earliest { $0.railProduct?.revision?.validFrom }
    }

    struct LaterImpact: Sendable {
        let day: Day
        let isHigher: Bool
    }

    func laterImpact(after primary: Day) -> LaterImpact? {
        guard let start = primary.railProduct?.sourceInterval?.start else { return nil }
        let baseline = primary.overall.severity
        guard baseline != nil || (primary.hasComponentOnlyRelevance && !primary.hasPeriodAlignedNoImpactConflict) else {
            return nil
        }
        let minimumRank = baseline?.rank ?? WSSISeverity.winterWeatherArea.rank
        guard let later = strongest(by: { day in
            guard let severity = day.overall.severity, severity.rank > minimumRank,
                  let laterStart = day.overall.sourceInterval?.start, laterStart > start else { return nil }
            return severity
        }) else { return nil }
        return .init(day: later, isHigher: baseline != nil)
    }

    struct OutlookPeriod: Sendable {
        struct Identity: Equatable, Sendable {
            let sourceDay: Int
            let window: DateInterval
        }

        let day: Day
        let identity: Identity
        var label: String
    }

    func outlook(at time: Date, timeZone: TimeZone?) -> [OutlookPeriod] {
        let periods = days.compactMap { day -> OutlookPeriod? in
            guard let interval = day.outlookTimingProduct?.sourceInterval else { return nil }
            return OutlookPeriod(
                day: day, identity: .init(sourceDay: day.number, window: interval),
                label: ForecastWindow(interval: interval).outlookLabel(at: time, timeZone: timeZone)
            )
        }.sorted { ($0.identity.window.start, $0.day.number) < ($1.identity.window.start, $1.day.number) }
        let labelCounts = Dictionary(grouping: periods, by: \.label)
        return periods.map { period in
            guard labelCounts[period.label]?.count != 1 else { return period }
            var period = period
            let sourceDay = period.day.number
            period.label = String(localized: "\(period.label) · Day \(sourceDay)")
            return period
        }
    }

    static func selectedOutlookPeriod(
        in periods: [OutlookPeriod], previous: OutlookPeriod.Identity?, at time: Date
    ) -> OutlookPeriod? {
        guard let previous else {
            return periods.first { period in
                let window = period.identity.window
                return window.start <= time && time < window.end
            } ?? periods.first
        }
        guard time < previous.window.end else { return periods.first }
        let exact = periods.filter { $0.identity.window == previous.window }
        if let match = exact.first(where: { $0.day.number == previous.sourceDay }) ?? exact.first {
            return match
        }

        // Only a unique greatest positive overlap provides a clear replacement.
        let overlaps = periods.compactMap { period -> (period: OutlookPeriod, duration: TimeInterval)? in
            let window = period.identity.window
            let start = max(window.start, previous.window.start, time)
            let end = min(window.end, previous.window.end)
            guard start < end else { return nil }
            return (period, end.timeIntervalSince(start))
        }.sorted { $0.duration > $1.duration }
        if let best = overlaps.first, overlaps.dropFirst().first?.duration != best.duration {
            return best.period
        }
        return periods.first
    }

    var outlookUnavailableTitle: LocalizedStringResource {
        if days.first?.overall.impact == .disabled { return "Winter Impacts is off" }
        if days.first?.overall.impact == .offLocation { return "Unavailable for this location" }
        if days.contains(where: \.detailPeriodEnded) { return "Forecast periods ended" }
        return "Forecast unavailable"
    }

    init(
        accepted: WSSIAcceptedAssessment?,
        currentLocation: WSSIAcceptedAssessment.Location?,
        enabled: Bool,
        at time: Date,
        stationarySince: Date? = nil,
        historicalCutoff: Date? = nil
    ) {
        let applicable: WSSIAcceptedAssessment?
        let missing: Impact
        var historical = false
        if !enabled {
            applicable = nil
            missing = .disabled
        } else if let currentLocation, accepted.map({
            Self.applies($0.location, to: currentLocation, at: time, stationarySince: stationarySince)
        }) ?? true {
            applicable = accepted
            missing = .unavailable
        } else if let accepted, let currentLocation, let historicalCutoff,
                  accepted.location.h3Cell == currentLocation.h3Cell,
                  historicalCutoff <= accepted.location.observedAt,
                  accepted.location.observedAt < currentLocation.observedAt,
                  time < Self.observationExpiry(accepted.location),
                  accepted.periods.contains(where: { period in
                      period.assessment.revision.map { time < $0.validTo } == true
                  }) {
            applicable = accepted
            missing = .unavailable
            historical = true
        } else {
            applicable = nil
            missing = .offLocation
        }

        location = applicable?.location
        refreshStatus = applicable?.refreshStatus
        isHistorical = historical
        days = Self.projectDays(applicable?.periods ?? [], missing: missing, at: time)
    }

    /// Qualifies only a neutral rail during reassessment. It does not establish point applicability.
    static func hasRelevantSource(in assessment: WSSIAcceptedAssessment, at time: Date) -> Bool {
        projectDays(assessment.periods, missing: .unavailable, at: time).contains { $0.railProduct != nil }
    }

    private static func projectDays(
        _ assessments: [WSSIAcceptedAssessment.Period], missing: Impact, at time: Date
    ) -> [Day] {
        (1...3).map { day in
            func project(_ product: WSSIProduct) -> Product {
                let period = assessments.first {
                    $0.assessment.day == day && $0.assessment.product == product
                }
                return Product(product: product, period: period, missing: missing, at: time)
            }

            return Day(
                number: day,
                overall: project(.overallImpact),
                components: WSSIProduct.allCases.filter { $0 != .overallImpact }.map(project)
            )
        }
    }

    static func observationExpiry(_ location: WSSIAcceptedAssessment.Location) -> Date {
        location.observedAt + LocationSession.foregroundMaximumAcceptedLocationAge
    }

    private static func applies(
        _ assessed: WSSIAcceptedAssessment.Location, to current: WSSIAcceptedAssessment.Location,
        at time: Date, stationarySince: Date?
    ) -> Bool {
        if assessed == current { return true }
        // The retained assessment keeps its own observation and still expires at its original deadline.
        guard let stationarySince else { return false }
        return assessed.point == current.point && assessed.h3Cell == current.h3Cell &&
            stationarySince <= assessed.observedAt && assessed.observedAt < current.observedAt &&
            time < observationExpiry(assessed)
    }

    private func strongest(by severity: (Day) -> WSSISeverity?) -> Day? {
        for level in WSSISeverity.allCases.reversed() {
            if let day = earliest(by: { severity($0) == level ? $0.overall.revision?.validFrom : nil }) {
                return day
            }
        }
        return nil
    }

    private func earliest(by start: (Day) -> Date?) -> Day? {
        // Independently retained slots can cross issuance boundaries. Compare source windows first.
        days.compactMap { day -> (day: Day, start: Date)? in
            guard let start = start(day) else { return nil }
            return (day, start)
        }.min { ($0.start, $0.day.number) < ($1.start, $1.day.number) }?.day
    }
}

extension WinterImpactsPresentation {
    struct ForecastWindow: Sendable {
        let interval: DateInterval

        static func calendarBoundaries(after time: Date, before end: Date, timeZone: TimeZone) -> [Date] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            guard let midnight = calendar.dateInterval(of: .day, for: time)?.end else { return [] }
            let boundaries = sequence(first: midnight) { calendar.dateInterval(of: .day, for: $0)?.end }
            return Array(boundaries.prefix { $0 < end })
        }

        func todayLabel(at time: Date, timeZone: TimeZone?) -> String? {
            guard time < interval.end else { return nil }
            if let label = relativeLabel(at: time, timeZone: timeZone) { return label }
            return absoluteLabel(timeZone: nil)
        }

        func absoluteLabel(timeZone: TimeZone?) -> String {
            let format = Self.absoluteFormat(timeZone: timeZone)
            return String(localized: "\(interval.start, format: format) to \(interval.end, format: format)")
        }

        func relativeLabel(at time: Date, timeZone: TimeZone?) -> String? {
            guard let timeZone, time < interval.end else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let startDay = calendar.startOfDay(for: interval.start)
            let endDay = calendar.startOfDay(for: interval.end)
            // The endpoint itself is excluded. A midnight endpoint adds no time on that date.
            let lastDay = interval.end == endDay
                ? (calendar.date(byAdding: .day, value: -1, to: endDay) ?? endDay) : endDay
            let first = dayLabel(startDay, relativeTo: time, calendar: calendar)
            if startDay == lastDay { return first }
            let today = calendar.startOfDay(for: time)
            if startDay == today, calendar.date(byAdding: .day, value: 1, to: today) == lastDay {
                return String(localized: "Today into tomorrow")
            }
            if lastDay == today, calendar.date(byAdding: .day, value: -1, to: today) == startDay {
                return String(localized: "Yesterday into today")
            }
            let last = dayLabel(lastDay, relativeTo: time, calendar: calendar)
            return String(localized: "\(first) into \(last)")
        }

        func outlookLabel(at time: Date, timeZone: TimeZone?) -> String {
            guard let timeZone else { return interval.start.formatted(Self.absoluteFormat(timeZone: nil)) }
            if interval.start <= time { return String(localized: "Today") }

            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let boundaries = [interval.start]
                + Self.calendarBoundaries(after: interval.start, before: interval.end, timeZone: timeZone)
                + [interval.end]
            // Measure actual elapsed time (including DST). Earlier dates win an exact tie.
            var predominantStart = interval.start
            var longest: TimeInterval = 0
            for (start, end) in zip(boundaries, boundaries.dropFirst()) {
                let duration = end.timeIntervalSince(start)
                if duration > longest {
                    longest = duration
                    predominantStart = start
                }
            }
            return dayLabel(calendar.startOfDay(for: predominantStart), relativeTo: time, calendar: calendar)
        }

        /// UTC is the absolute provenance fallback when the assessed location's zone is unavailable.
        static func absoluteFormat(timeZone: TimeZone?) -> Date.FormatStyle {
            var style = Date.FormatStyle(date: .abbreviated, time: .shortened).timeZone(.specificName(.short))
            style.timeZone = timeZone ?? .gmt
            return style
        }

        private func dayLabel(_ day: Date, relativeTo time: Date, calendar: Calendar) -> String {
            let distance = calendar.dateComponents([.day], from: calendar.startOfDay(for: time), to: day).day
            switch distance {
            case 0: return String(localized: "Today")
            case 1: return String(localized: "Tomorrow")
            case -1: return String(localized: "Yesterday")
            default:
                var style = if let distance, (2...6).contains(distance) {
                    Date.FormatStyle().weekday(.wide)
                } else {
                    Date.FormatStyle(date: .abbreviated, time: .omitted)
                }
                style.timeZone = calendar.timeZone
                return day.formatted(style)
            }
        }
    }
}

extension WSSISeverity {
    enum ImpactColorFamily: Sendable {
        case blueGray, yellow, orange, red, purple
    }

    /// Operational WPC Day 1 Overall renderer: https://mapservices.weather.noaa.gov/vector/rest/services/outlooks/wpc_wssi/MapServer/1
    var impactColorFamily: ImpactColorFamily {
        switch self {
        case .winterWeatherArea: .blueGray
        case .minor: .yellow
        case .moderate: .orange
        case .major: .red
        case .extreme: .purple
        }
    }

    var headline: LocalizedStringResource {
        switch self {
        case .winterWeatherArea: "Winter Weather Expected"
        case .minor: "Minor Impacts"
        case .moderate: "Moderate Impacts"
        case .major: "Major Impacts"
        case .extreme: "Extreme Impacts"
        }
    }

    var classification: LocalizedStringResource {
        switch self {
        case .winterWeatherArea: "Winter Weather Area"
        case .minor: "Minor"
        case .moderate: "Moderate"
        case .major: "Major"
        case .extreme: "Extreme"
        }
    }

    var meaning: LocalizedStringResource {
        switch self {
        case .winterWeatherArea: "Winter weather and winter driving conditions are expected."
        case .minor: "Minor disruptions to daily life are possible."
        case .moderate: "Daily routines may be disrupted, and travel may be hazardous."
        case .major: "Widespread disruptions and dangerous travel are possible."
        case .extreme: "Substantial disruptions are expected, with potentially impossible travel."
        }
    }

    fileprivate var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

private extension WinterImpactsPresentation.Product {
    init(
        product: WSSIProduct, period: WSSIAcceptedAssessment.Period?,
        missing: WinterImpactsPresentation.Impact, at time: Date
    ) {
        self.product = product
        let assessment = period?.assessment
        revision = assessment?.revision
        sourceStatus = assessment?.sourceStatus ?? .unknown
        pollHealth = assessment?.pollHealth ?? .unknown
        coverage = period?.coverage ?? .unknown
        if let revision {
            // A retained assessment still observes the accepted source's exclusive end.
            if time < revision.validFrom {
                validity = .notYetValid
            } else {
                validity = time < revision.validTo ? .valid : .expired
            }
        } else {
            validity = .neverAccepted
        }

        switch assessment?.impact {
        case nil: impact = missing
        case .disabled: impact = .disabled
        case .invalidPoint: impact = .offLocation
        case _ where validity == .expired: impact = .expired
        case _ where validity == .neverAccepted: impact = .unavailable
        case .unavailable: impact = .unavailable
        case .match(let severity): impact = .match(severity)
        case .noMatchUnknownApplicability: impact = .noMatchUnknownApplicability
        case .noImpact: impact = .noImpact
        }
    }
}
