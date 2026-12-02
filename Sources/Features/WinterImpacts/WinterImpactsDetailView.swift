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
            WinterImpactDetailRow(product: day.overall)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardBackground(cornerRadius: SkyAwareRadius.card)

            if let savedForecastNotice {
                Text(savedForecastNotice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("Components").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(day.components, id: \.product) { component in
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
    private var isOverall: Bool { product.product == .overallImpact }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(product.detailTitle)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(product.detailClassification)
                .font(isOverall ? .title2.weight(.semibold) : product.severity == nil ? .body : .body.weight(.semibold))
                .foregroundStyle(product.impact == .confirmedNoImpact ? .secondary : .primary)
                .accessibilityIdentifier("winter-classification-\(product.product.rawValue)")
            if let explanation = product.detailDefinition {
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
    var detailTitle: LocalizedStringKey {
        switch product {
        case .overallImpact: "Overall Impact"
        case .snowAmount: "Snow Amount"
        case .snowLoad: "Snow Load"
        case .iceAccumulation: "Ice Accumulation"
        case .blowingSnow: "Blowing Snow"
        }
    }

    var detailDefinition: LocalizedStringKey? {
        switch product {
        case .overallImpact:
            switch severity {
            case .winterWeatherArea: "Winter weather is expected with little disruption."
            case .minor: "A few inconveniences to daily life are possible."
            case .moderate: "Daily routines may be disrupted, and travel may be hazardous."
            case .major: "Significant disruptions and widespread closures are possible."
            case .extreme: "Severe, widespread disruptions may make travel impossible."
            case nil: nil
            }
        case .snowAmount: "Potential impacts from accumulated snowfall."
        case .snowLoad: "Potential impacts from the weight of snow on trees and structures."
        case .iceAccumulation: "Potential impacts from ice buildup and wind."
        case .blowingSnow: "Reduced visibility or drifting snow when winds pick up."
        }
    }

    var detailClassification: LocalizedStringKey {
        switch impact {
        case .disabled: "Winter Impacts is off"
        case .offLocation: "Unavailable for this location"
        case .unavailable: "Impact unknown"
        case .expired: "Forecast period ended"
        case .noMatchUnknownCoverage: "Impact unknown"
        case .confirmedNoImpact: "No local impact"
        case .match(.winterWeatherArea): "Winter Weather Area"
        case .match(.minor): "Minor"
        case .match(.moderate): "Moderate"
        case .match(.major): "Major"
        case .match(.extreme): "Extreme"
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
    let openDetail: (Int) -> Void
}

struct TodayWinterImpactsSection<Awareness: View>: View {
    @Environment(\.todayWinterImpacts) private var inputs
    @State private var selectedDay: Int?

    @ViewBuilder let awareness: (TodayWinterImpactsDisplay?) -> Awareness

    var body: some View {
        if let inputs {
            let now = Date.now
            let accepted = inputs.accepted.wrappedValue
            let boundaries = accepted?.periods.compactMap { $0.assessment.revision?.validTo } ?? []
            let dates = boundaries + [inputs.locationExpiry()].compactMap { $0 }

            TimelineView(.explicit([now] + Set(dates.filter { $0 > now }).sorted())) { context in
                let time = max(context.date, .now)
                let projection = WinterImpactsPresentation(
                    accepted: inputs.accepted.wrappedValue, currentLocation: inputs.locationAt(time),
                    enabled: inputs.isEnabled(), at: time
                )
                awareness(.init(projection: projection, refreshActive: inputs.refreshActive.wrappedValue) {
                    selectedDay = $0
                })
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
    let projection: WinterImpactsPresentation
    let winterOwnsHero: Bool
    let refreshActive: Bool
    let action: (Int) -> Void

    var body: some View {
        if let day = projection.railDay(winterOwnsHero: winterOwnsHero), let product = day.railProduct {
            let supportingProduct = winterOwnsHero ? day.components.first {
                $0.severity != nil && $0.sourceInterval == product.sourceInterval
            } : nil
            button(for: day.number, product: supportingProduct ?? product)
        }
    }

    private func button(for day: Int, product: WinterImpactsPresentation.Product) -> some View {
        Button {
            action(day)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Label("Winter Impacts", systemImage: "snowflake")
                    .font(.headline)
                if product.product != .overallImpact {
                    Text(product.detailTitle).font(.subheadline.weight(.semibold))
                }
                if !winterOwnsHero || product.product != .overallImpact {
                    Text(product.detailClassification).font(.subheadline)
                }
                Text("Day \(day)")
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.72))
                if let interval = product.sourceInterval {
                    Text(interval)
                        .font(.footnote)
                        .foregroundStyle(.primary.opacity(0.72))
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(14)
            .padding(.trailing, 16)
            .overlay(alignment: .trailing) {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary.opacity(0.72))
                    .padding(.trailing, 14)
                    .accessibilityHidden(true)
            }
            .todayCardBackground(cornerRadius: SkyAwareRadius.card)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the winter forecast details.")
        .accessibilityIdentifier("summary-winter-impacts-rail")
        .overlay(alignment: .topTrailing) {
            TodayActivityDot(isActive: refreshActive, accessibilityLabel: "Refreshing Winter Impacts")
                .padding(14)
        }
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
                                period(day, .snowAmount, .match(.minor), now: now)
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
                    liveAssessment = .init(
                        location: location, periods: [period(2, .snowAmount, .match(.minor))],
                        refreshStatus: .reconciled([])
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
