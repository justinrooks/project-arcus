import ArcusCore
import SwiftUI

/// Push from a Today entry with its selected source day and the owner's live accepted inputs.
struct WinterImpactsDetailView: View {
    @Binding private var accepted: WSSIAcceptedAssessment?
    private let locationAt: (Date) -> WSSIAcceptedAssessment.Location?
    private let locationExpiry: () -> Date?
    private let isEnabled: () -> Bool
    @Environment(RuntimeConnectivityState.self) private var connectivity: RuntimeConnectivityState?
    @State private var selectedDay: Int

    init(
        initialDay: Int,
        accepted: WSSIAcceptedAssessment?,
        currentLocation: WSSIAcceptedAssessment.Location?,
        enabled: Bool
    ) {
        self.init(
            initialDay: initialDay, accepted: .constant(accepted),
            locationAt: { _ in currentLocation }, locationExpiry: { nil }, isEnabled: { enabled }
        )
    }

    init(
        initialDay: Int,
        accepted: Binding<WSSIAcceptedAssessment?>,
        locationAt: @escaping (Date) -> WSSIAcceptedAssessment.Location?,
        locationExpiry: @escaping () -> Date?,
        isEnabled: @escaping () -> Bool
    ) {
        _selectedDay = State(initialValue: (1...3).contains(initialDay) ? initialDay : 1)
        _accepted = accepted
        self.locationAt = locationAt
        self.locationExpiry = locationExpiry
        self.isEnabled = isEnabled
    }

    var body: some View {
        let now = Date.now
        let boundaries = accepted?.periods.compactMap { $0.assessment.revision }
            .flatMap { [$0.validFrom, $0.validTo] } ?? []
        let dates = boundaries + [locationExpiry()].compactMap { $0 }
        TimelineView(.explicit([now] + Set(dates.filter { $0 > now }).sorted())) { context in
            let time = max(context.date, .now)
            let projection = WinterImpactsPresentation(
                accepted: accepted, currentLocation: locationAt(time), enabled: isEnabled(), at: time
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Forecast day", selection: $selectedDay) {
                        ForEach(projection.days, id: \.number) { day in
                            Text("Day \(day.number)").tag(day.number)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("winter-forecast-day")

                    if let day = projection.days.first(where: { $0.number == selectedDay }) {
                        WinterImpactsDetailContent(
                            day: day, refreshStatus: projection.refreshStatus,
                            isOffline: connectivity?.generalPathAvailability == .unavailable
                        )
                    }
                }
                .padding(20)
            }
        }
        .background(.skyAwareBackground)
        .navigationTitle("Winter Impacts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.skyAwareBackground, for: .navigationBar)
    }
}

private struct WinterImpactsDetailContent: View {
    let day: WinterImpactsPresentation.Day
    let refreshStatus: WSSIAcceptedAssessment.RefreshStatus?
    let isOffline: Bool

    private var savedForecastNotice: LocalizedStringKey? {
        let applicableProducts = ([day.overall] + day.components).filter {
            $0.validity == .valid || $0.validity == .notYetValid
        }
        guard !applicableProducts.isEmpty else { return nil }
        if isOffline { return "Offline. Showing saved forecast information." }

        let updateUnavailable = applicableProducts.contains { product in
            switch refreshStatus {
            case .manifestFailed:
                return true
            case .reconciled(let results):
                if results.contains(where: { result in
                    guard result.day == day.number, result.product == product.product else { return false }
                    switch result.outcome {
                    case .failed(_, let retained), .unavailable(let retained):
                        return retained == product.revision?.revision
                    case .current, .accepted:
                        return false
                    }
                }) { return true }
            default:
                break
            }
            return product.sourceStatus == .unavailable || product.pollHealth == .failed
        }
        return updateUnavailable ? "A forecast update is unavailable. Showing saved information." : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WinterImpactDetailRow(
                product: day.overall,
                classificationOverride: day.hasConflictingNoImpact ? day.railHeadline : nil
            )
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardBackground(cornerRadius: SkyAwareRadius.card)

            if day.hasConflictingNoImpact {
                Text("Overall shows no local impact. Individual component forecasts indicate possible impacts.")
                    .font(.subheadline)
            }

            if let savedForecastNotice {
                Text(savedForecastNotice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("Components").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(day.orderedComponents, id: \.product) { component in
                    Divider()
                    WinterImpactDetailRow(product: component)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardBackground(cornerRadius: SkyAwareRadius.card)

            Text("Source: [NOAA Weather Prediction Center](https://www.wpc.ncep.noaa.gov/wwd/wssi/wssi.php)")
                .font(.footnote)
        }
    }
}

private struct WinterImpactDetailRow: View {
    let product: WinterImpactsPresentation.Product
    var classificationOverride: LocalizedStringResource? = nil
    private var isOverall: Bool { product.product == .overallImpact }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(product.name)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(classificationOverride ?? product.detailClassification)
                .font(isOverall ? .title2.weight(.semibold) : product.severity == nil ? .body : .body.weight(.semibold))
                .foregroundStyle(product.impact == .confirmedNoImpact ? .secondary : .primary)
                .accessibilityIdentifier("winter-classification-\(product.product.rawValue)")
            if let explanation = product.meaning {
                Text(explanation).font(.subheadline).foregroundStyle(.secondary)
            }
            if product.impact == .noMatchUnknownCoverage {
                Text("Coverage is unverified.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let revision = product.revision {
                let date = Date.FormatStyle(date: .abbreviated, time: .shortened)
                Text("From \(revision.validFrom, format: date)\nUntil \(revision.validTo, format: date)")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("Issued \(revision.issuedAt, format: date)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

extension WinterImpactsPresentation.Product {
    var detailClassification: LocalizedStringResource {
        switch impact {
        case .disabled: "Winter Impacts is off"
        case .offLocation: "Unavailable for this location"
        case .unavailable: "Impact unknown"
        case .expired: "Forecast period ended"
        case .noMatchUnknownCoverage: "Impact unknown"
        case .confirmedNoImpact: "No local impact"
        case .match(let severity): severity.classification
        }
    }
}

struct TodayWinterImpactsInputs {
    let accepted: Binding<WSSIAcceptedAssessment?>
    let refreshActive: Binding<Bool>
    let locationAt: (Date) -> WSSIAcceptedAssessment.Location?
    let locationExpiry: () -> Date?
    let isEnabled: () -> Bool
}

extension EnvironmentValues {
    @Entry var todayWinterImpacts: TodayWinterImpactsInputs? = nil
}

/// Owns the accepted assessment for the lifetime of Today's navigation stack.
struct TodayWinterImpactsScope: ViewModifier {
    @Environment(\.dependencies) private var dependencies
    @Environment(LocationSession.self) private var locationSession: LocationSession?
    @AppStorage(WinterImpactsPreference.enabledKey, store: UserDefaults.shared) private var choice: Bool?
    @State private var accepted: WSSIAcceptedAssessment?
    @State private var refreshActive = false

    func body(content: Content) -> some View {
        let point = currentLocation(at: .now)
        content
            .environment(\.todayWinterImpacts, TodayWinterImpactsInputs(
                accepted: $accepted, refreshActive: $refreshActive, locationAt: currentLocation(at:),
                locationExpiry: { locationSession?.acceptedPointExpiresAt }, isEnabled: { choice == true }
            ))
            .task {
                refreshActive = false
                guard let service = dependencies.wssi else { return }
                for await active in await service.refreshActivityUpdates() {
                    guard !Task.isCancelled else { return }
                    refreshActive = active
                }
            }
            .task(id: point) {
                guard !Task.isCancelled else { return }
                guard let point, let service = dependencies.wssi else {
                    accepted = nil
                    return
                }
                for await _ in await service.assessmentUpdates() {
                    let update = try? await service.assessment(at: .now)
                    guard !Task.isCancelled else { return }
                    if let update, update.location == point, currentLocation(at: .now) == point {
                        accepted = update
                    }
                }
            }
    }

    private func currentLocation(at time: Date) -> WSSIAcceptedAssessment.Location? {
        guard choice == true else { return nil }
        return locationSession?.acceptedCurrentPoint(at: time).flatMap(WSSIAcceptedAssessment.Location.init)
    }
}

struct TodayWinterImpactsDisplay {
    let projection: WinterImpactsPresentation
    let refreshActive: Bool
    let time: Date
    let timeZone: TimeZone?
    let openDetail: (Int) -> Void

    func timing(for interval: DateInterval?) -> String? {
        interval.flatMap {
            WinterImpactsPresentation.ForecastWindow(interval: $0).todayLabel(at: time, timeZone: timeZone)
        }
    }
}

struct TodayWinterImpactsSection<Awareness: View>: View {
    @Environment(\.todayWinterImpacts) private var inputs
    @State private var selectedDay: Int?
    @State private var clockChange = Date.distantPast

    let timeZone: TimeZone?
    @ViewBuilder let awareness: (TodayWinterImpactsDisplay?) -> Awareness

    var body: some View {
        if let inputs {
            let now = max(clockChange, .now)
            let revisions = inputs.accepted.wrappedValue?.periods.compactMap { $0.assessment.revision } ?? []
            let dates = revisions.flatMap { [$0.validFrom, $0.validTo] } + [inputs.locationExpiry()].compactMap { $0 }
            let midnights = timeZone.map {
                WinterImpactsPresentation.ForecastWindow.calendarBoundaries(
                    after: now, before: revisions.map(\.validTo).max() ?? now, timeZone: $0
                )
            } ?? []

            TimelineView(.explicit([now] + Set((dates + midnights).filter { $0 > now }).sorted())) { context in
                let time = max(context.date, .now)
                let projection = WinterImpactsPresentation(
                    accepted: inputs.accepted.wrappedValue, currentLocation: inputs.locationAt(time),
                    enabled: inputs.isEnabled(), at: time
                )
                awareness(.init(
                    projection: projection, refreshActive: inputs.refreshActive.wrappedValue,
                    time: time, timeZone: timeZone, openDetail: { selectedDay = $0 }
                ))
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                clockChange = .now
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                clockChange = .now
            }
            .navigationDestination(item: $selectedDay) { day in
                WinterImpactsDetailView(
                    initialDay: day, accepted: inputs.accepted, locationAt: inputs.locationAt,
                    locationExpiry: inputs.locationExpiry, isEnabled: inputs.isEnabled
                )
            }
        } else {
            awareness(nil)
        }
    }
}

struct WinterImpactsRailButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    let winter: TodayWinterImpactsDisplay
    let winterOwnsHero: Bool

    var body: some View {
        if let day = winter.projection.railDay(winterOwnsHero: winterOwnsHero),
           let product = day.railProduct {
            button(for: day, timing: winter.timing(for: product.sourceInterval))
        }
    }

    private func button(for day: WinterImpactsPresentation.Day, timing: String?) -> some View {
        let accent = day.overall.severity?.impactColorFamily.awarenessAccent ?? .secondary
        let hazards = day.railComponents.map { component in
            if day.requiresComponentSeverity(component), let severity = component.severity {
                return String(localized: "\(component.name) (\(severity.classification))")
            }
            return String(localized: component.name)
        }
        let escalation = winter.projection.laterEscalation(after: day)
        let shape = RoundedRectangle(cornerRadius: SkyAwareRadius.large, style: .continuous)

        return Button {
            winter.openDetail(day.number)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("Winter Impacts").todaySupportingText()
                    } icon: {
                        Image(systemName: "snowflake")
                            .foregroundStyle(accent)
                            .accessibilityHidden(true)
                    }
                    .font(.footnote.weight(.medium))
                    if !winterOwnsHero, let headline = day.railHeadline {
                        Text(headline).font(.headline)
                    }
                    if !hazards.isEmpty {
                        Text(hazards.joined(separator: " · "))
                            .font(winterOwnsHero ? .subheadline.weight(.semibold) : .subheadline)
                    }
                    if day.hasPeriodAlignedNoImpactConflict {
                        Text("Overall shows no local impact.")
                            .font(.caption)
                            .todaySupportingText()
                    }
                    if !winterOwnsHero, let timing {
                        Text(timing).font(.caption).todaySupportingText()
                    }
                    if let escalation, let severity = escalation.overall.severity,
                       let laterTiming = winter.timing(for: escalation.overall.sourceInterval) {
                        Label {
                            Text("Higher impact: \(severity.headline) · \(laterTiming)")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "arrow.up.right")
                                .foregroundStyle(severity.impactColorFamily.awarenessAccent)
                                .accessibilityHidden(true)
                        }
                        .font(.caption.weight(.medium))
                        .padding(.top, 3)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                AwarenessNavigationChevron(accent: accent)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
            .multilineTextAlignment(.leading)
            .padding(.leading, 32)
            .padding(.trailing, 16)
            .padding(.vertical, 13)
            .frame(minHeight: 44)
            .background {
                shape.fill(TodaySurfaceStyle.content(for: colorScheme))
                    .overlay {
                        if day.overall.severity != nil {
                            AwarenessSemanticTint(accent: accent, isQuiet: false)
                        }
                    }
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(accent)
                            .frame(width: 5)
                            .padding(.leading, 12)
                            .padding(.vertical, 12)
                            .accessibilityHidden(true)
                    }
                    .clipShape(shape)
            }
            .overlay {
                shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.14 : 0.08), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
        }
        .buttonStyle(SkyAwarePressableButtonStyle(cornerRadius: SkyAwareRadius.large, pressedScale: 0.992,
                                                 pressedOverlayOpacity: 0.06))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the winter forecast details.")
        .accessibilityIdentifier("summary-winter-impacts-rail")
        .overlay(alignment: .topTrailing) {
            TodayActivityDot(isActive: winter.refreshActive, accessibilityLabel: "Refreshing Winter Impacts")
                .padding(12)
        }
    }
}

extension WSSISeverity.ImpactColorFamily {
    var awarenessAccent: Color {
        Color(uiColor: UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark
            switch self {
            case .blueGray: return dark ? UIColor(red: 0.57, green: 0.69, blue: 0.80, alpha: 1)
                : UIColor(red: 0.29, green: 0.42, blue: 0.54, alpha: 1)
            case .yellow: return dark ? .systemYellow : UIColor(red: 0.53, green: 0.40, blue: 0.03, alpha: 1)
            case .orange: return dark ? .systemOrange : UIColor(red: 0.71, green: 0.31, blue: 0.05, alpha: 1)
            case .red: return dark ? .systemRed : UIColor(red: 0.72, green: 0.20, blue: 0.25, alpha: 1)
            case .purple: return dark ? .systemPurple : UIColor(red: 0.49, green: 0.27, blue: 0.66, alpha: 1)
            }
        })
    }
}

#if DEBUG
struct WinterImpactsDetailFixture: View {
    @State private var connectivity: RuntimeConnectivityState
    private let offline: Bool
    private let location = WSSIAcceptedAssessment.Location(
        point: .init(latitude: 39, longitude: -105), h3Cell: 1, observedAt: .distantPast
    )

    init() {
        let offline = ProcessInfo.processInfo.environment["UI_TESTS_WINTER_IMPACTS_OFFLINE"] == "1"
        let connectivity = RuntimeConnectivityState()
        connectivity.updateGeneralPathAvailability(isSatisfied: !offline)
        _connectivity = State(initialValue: connectivity)
        self.offline = offline
    }

    @State private var liveAssessment: WSSIAcceptedAssessment?
    @State private var refreshActive = false
    @State private var moved = false
    @State private var alertCount = 2
    @State private var missingRegionContext = false
    @State private var calmForecast = false
    @State private var hasFireAssessment = true

    private var heroDay: Int? {
        ProcessInfo.processInfo.environment["UI_TESTS_WINTER_IMPACTS_HERO_DAY"].flatMap(Int.init)
    }

    var body: some View {
        let railFixture = ProcessInfo.processInfo.environment["UI_TESTS_WINTER_IMPACTS_RAIL"] == "1"
        let dayTwo = [
            period(2, .overallImpact, .noMatchUnknownCoverage),
            period(2, .snowAmount, .match(.major)),
            period(2, .snowLoad, .confirmedNoImpact)
        ]
        let status: WSSIAcceptedAssessment.RefreshStatus = offline
            ? .notAttempted : .manifestFailed(.httpStatus(503, retryAfterSeconds: nil))

        Group {
            if railFixture {
                railToday
                    .task {
                        let periods = heroDay.map { day in
                            let now = Date.now
                            return [
                                period(day, .overallImpact, .match(day == 1 ? .moderate : .major), now: now),
                                period(day, .snowAmount, .match(day == 1 ? .major : .minor), now: now),
                                period(3, .overallImpact, .match(day == 1 ? .extreme : .moderate), now: now)
                            ]
                        } ?? dayTwo
                        liveAssessment = .init(location: location, periods: periods, refreshStatus: status)
                    }
            } else {
                let accepted = WSSIAcceptedAssessment(location: location, periods: dayTwo + [
                    period(1, .overallImpact, .match(.moderate)),
                    period(1, .snowLoad, .match(.winterWeatherArea)),
                    period(3, .overallImpact, .match(.major), expired: true),
                    period(3, .blowingSnow, .match(.major), expired: true)
                ], refreshStatus: status)
                NavigationStack {
                    NavigationLink("Open Day 2") {
                        WinterImpactsDetailView(
                            initialDay: 2, accepted: accepted, currentLocation: location, enabled: true
                        )
                    }
                }
            }
        }
        .environment(connectivity)
    }

    private var railToday: some View {
        VStack(spacing: 0) {
            NavigationStack {
                ScrollView {
                    SummaryView(
                        locationDisplayName: "Test area",
                        stormRisk: calmForecast ? .allClear : .enhanced,
                        severeRisk: calmForecast ? .allClear : .tornado(probability: 0.10),
                        fireRisk: hasFireAssessment ? (calmForecast ? .clear : .elevated) : nil,
                        alerts: heroDay == nil ? [warning] : Array([watch, warning].prefix(alertCount)),
                        locationTimeZone: .gmt,
                        todayContentState: .current,
                        localAlertsDisplayState: .current(content: .populated, source: .cached),
                        readinessState: missingRegionContext ? .locationUnavailable : .ready,
                        resolutionState: .init(), showsOfflineToken: offline,
                        onOpenMapLayer: { _ in }, onOpenAlerts: {}, onOpenOutlooks: {}
                    )
                    .toolbar(.hidden, for: .navigationBar)
                }
                .accessibilityIdentifier("summary-scroll")
            }
            .environment(\.todayWinterImpacts, .init(
                accepted: $liveAssessment,
                refreshActive: $refreshActive,
                locationAt: { _ in
                    moved ? .init(point: .init(latitude: 38, longitude: -105), h3Cell: 2, observedAt: .now) : location
                },
                locationExpiry: { nil },
                isEnabled: { true }
            ))

            HStack {
                if ProcessInfo.processInfo.environment["UI_TESTS_WINTER_IMPACTS_ACTIVITY"] == "1" {
                    Button("Toggle refresh") { refreshActive.toggle() }
                }
                if heroDay != nil {
                    Button("Remove highest alert") { alertCount = max(0, alertCount - 1) }
                    Button("Toggle regional context") { missingRegionContext.toggle() }
                }
                Button("Accept updated forecast") {
                    if calmForecast { hasFireAssessment = false }
                    calmForecast = heroDay != nil
                    let now = Date.now
                    var periods = [period(2, .snowAmount, .match(.minor), now: now)]
                    if heroDay == nil {
                        periods.append(period(2, .overallImpact, .confirmedNoImpact, now: now))
                    }
                    liveAssessment = .init(
                        location: location, periods: periods, refreshStatus: .reconciled([])
                    )
                }
                Button("Move outside forecast") { moved = true }
            }
            .font(.caption)
            .dynamicTypeSize(.medium)
            .padding(6)
            .frame(maxWidth: .infinity)
            .background(.background)
        }
    }

    private var warning: AlertDTO { alert(title: "Severe Thunderstorm Warning") }
    private var watch: AlertDTO { alert(title: "Tornado Watch") }

    private func alert(title: String) -> AlertDTO {
        AlertDTO(
            id: title, messageId: title, currentRevisionSent: .now,
            title: title, headline: "A severe thunderstorm is nearby.",
            issued: .now - 900, expires: .now + 3_600, ends: .now + 3_600,
            messageType: "Alert", sender: "NWS Test Office", severity: "Extreme", urgency: "Immediate",
            certainty: "Likely", description: "A severe thunderstorm is nearby.", instruction: "Seek shelter.",
            response: "Execute", areaSummary: "Test area",
            tornadoDetection: nil, tornadoDamageThreat: nil, maxWindGust: nil, maxHailSize: nil,
            windThreat: nil, hailThreat: nil, thunderstormDamageThreat: nil,
            flashFloodDetection: nil, flashFloodDamageThreat: nil
        )
    }

    private func period(
        _ day: Int, _ product: WSSIProduct, _ impact: WSSIPointAssessment.Impact,
        expired: Bool = false, now: Date = .now
    ) -> WSSIAcceptedAssessment.Period {
        let start = expired ? now - 172_800 : now + Double(day - 1) * 86_400 - 3_600
        return .init(assessment: .init(
            product: product, day: day, point: location.point,
            revision: .init(revision: UUID(), issuedAt: .now, validFrom: start, validTo: start + 86_400,
                            gisFileDate: nil, gisIngestDate: nil, retrievedAt: .now, geometryPath: "/geometry"),
            validity: expired ? .expired : day == 1 ? .valid : .notYetValid,
            sourceStatus: .available, pollHealth: .successful, impact: impact
        ), coverage: .unknown)
    }
}
#endif
