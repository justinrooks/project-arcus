import ArcusCore
import SwiftUI

/// Push from a Today entry with the owner's live accepted inputs.
struct WinterImpactsDetailView: View {
    private let inputs: TodayWinterImpactsInputs
    private let timeZone: TimeZone?
    @Environment(RuntimeConnectivityState.self) private var connectivity: RuntimeConnectivityState?
    @State private var selection: WinterImpactsPresentation.OutlookPeriod.Identity?
    @State private var selectionFeedback = 0
    @State private var clockChange = Date.distantPast

    init(
        accepted: WSSIAcceptedAssessment?,
        currentLocation: WSSIAcceptedAssessment.Location?,
        enabled: Bool,
        timeZone: TimeZone? = nil
    ) {
        self.init(
            inputs: .init(
                accepted: .constant(accepted), refreshActive: .constant(false), locationAt: { _ in currentLocation },
                locationExpiry: { nil }, isEnabled: { enabled }
            ),
            timeZone: timeZone
        )
    }

    init(inputs: TodayWinterImpactsInputs, timeZone: TimeZone?) {
        self.inputs = inputs
        self.timeZone = timeZone
    }

    var body: some View {
        let now = max(clockChange, .now)
        let revisions = inputs.revisions
        let dates = revisions.flatMap { [$0.validFrom, $0.validTo] } + inputs.locationDeadlines
        let midnights = timeZone.map { zone -> [Date] in
            guard let lastEnd = revisions.map(\.validTo).max() else { return [] }
            return WinterImpactsPresentation.ForecastWindow.calendarBoundaries(
                after: now, before: lastEnd, timeZone: zone
            )
        } ?? []
        TimelineView(.explicit([now] + Set((dates + midnights).filter { $0 > now }).sorted())) { context in
            let time = max(context.date, .now)
            let projection = inputs.projection(at: time)
            let periods = projection.outlook(at: time, timeZone: timeZone)
            let selected = WinterImpactsPresentation.selectedOutlookPeriod(
                in: periods, previous: selection, at: time
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    WinterOutlook(periods: periods, selected: selected?.identity) { identity in
                        selection = identity
                        selectionFeedback += 1
                    }
                    if let day = selected?.day {
                        WinterImpactsDetailContent(
                            day: day, projection: projection,
                            isOffline: connectivity?.generalPathAvailability == .unavailable,
                            time: time, timeZone: timeZone
                        )
                    } else {
                        ContentUnavailableView {
                            Label(inputs.emptyOutlookTitle(projection, at: time), systemImage: "snowflake")
                        }
                        .accessibilityIdentifier("winter-outlook-unavailable")
                    }
                }
                .padding(16)
            }
            .animation(nil, value: revisions)
            .accessibilityIdentifier("winter-detail-scroll")
            .onChange(of: selected?.identity, initial: true) { _, identity in
                // The tile and Detail already render the same resolved period.
                // Remember its window for the next accepted update or clock boundary.
                if let identity { selection = identity }
            }
        }
        .sensoryFeedback(.selection, trigger: selectionFeedback)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            clockChange = .now
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            clockChange = .now
        }
        .background(.skyAwareBackground)
        .navigationTitle("Winter Impacts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.skyAwareBackground, for: .navigationBar)
    }
}

private struct WinterImpactsDetailContent: View {
    let day: WinterImpactsPresentation.Day
    let projection: WinterImpactsPresentation
    let isOffline: Bool
    let time: Date
    let timeZone: TimeZone?

    private var savedForecastNotice: LocalizedStringKey? {
        if projection.isHistorical { return "Last resolved forecast for the previous location." }
        let applicableProducts = ([day.overall] + day.components).filter {
            $0.validity == .valid || $0.validity == .notYetValid
        }
        guard !applicableProducts.isEmpty else { return nil }
        if isOffline { return "Offline. Showing saved forecast information." }

        let updateUnavailable = applicableProducts.contains { product in
            switch projection.refreshStatus {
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
        VStack(alignment: .leading, spacing: 20) {
            WinterImpactHero(day: day, time: time, timeZone: timeZone, notice: savedForecastNotice)
            VStack(alignment: .leading, spacing: 8) {
                Text("Impact Breakdown").font(.headline).accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    let components = day.orderedComponents
                    ForEach(components, id: \.product) { component in
                        if component.product != components.first?.product { Divider() }
                        WinterImpactComponentRow(component: component, day: day, timeZone: timeZone)
                    }
                }
                .padding(.horizontal, 12)
                .cardBackground(cornerRadius: SkyAwareRadius.card)
            }
            WinterForecastInformation(day: day, timeZone: timeZone)
        }
        .contentTransition(.identity)
    }
}

private struct WinterImpactHero: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var minimumHeight: CGFloat = 0

    let day: WinterImpactsPresentation.Day
    let time: Date
    let timeZone: TimeZone?
    let notice: LocalizedStringKey?

    var body: some View {
        let colorFamily = day.overall.severity?.impactColorFamily
        let accent = colorFamily?.awarenessAccent ?? .winterForecastSupporting
        let icon = day.overall.impact == .noImpact && !day.hasConflictingNoImpact
            ? "checkmark.circle" : "snowflake"
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text("Overall Winter Impact")
                    .foregroundStyle(Color.winterForecastSupporting)
            } icon: {
                Image(systemName: icon)
                    .foregroundStyle(accent)
            }
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            Text(day.detailHeadline)
                .font(.title2.bold())
                .accessibilityIdentifier("winter-classification-Overall_Impact")
            if let product = day.detailTimingProduct, product.validity != .expired,
               let interval = product.sourceInterval,
               let timing = WinterImpactsPresentation.ForecastWindow(interval: interval)
                .todayLabel(at: time, timeZone: timeZone) {
                Text(product.product == .overallImpact ? timing : String(localized: "\(product.name) · \(timing)"))
                    .font(.subheadline.weight(.medium))
                    .accessibilityIdentifier("winter-hero-validity")
            }
            if let explanation = day.detailExplanation {
                Text(explanation).font(.subheadline).foregroundStyle(Color.winterForecastSupporting)
            }
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(Color.winterForecastSupporting)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.height
        } action: { height in
            // The new text takes its natural space immediately. Only surplus height eases away.
            let contracts = height < minimumHeight
            withAnimation(!reduceMotion && contracts ? .smooth(duration: 0.30) : nil) {
                minimumHeight = height
            }
        }
        .frame(minHeight: reduceMotion ? nil : minimumHeight, alignment: .topLeading)
        .background {
            AwarenessSemanticTint(accent: colorFamily?.awarenessBackgroundTint ?? .clear, isQuiet: false)
                .animation(SkyAwareMotion.message(reduceMotion), value: colorFamily)
                .geometryGroup()
                .clipShape(.rect(cornerRadius: SkyAwareRadius.card))
        }
        .cardBackground(cornerRadius: SkyAwareRadius.card)
    }
}

private struct WinterOutlook: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let periods: [WinterImpactsPresentation.OutlookPeriod]
    let selected: WinterImpactsPresentation.OutlookPeriod.Identity?
    let onSelect: (WinterImpactsPresentation.OutlookPeriod.Identity) -> Void

    var body: some View {
        let layout = typeSize >= .xxxLarge
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        VStack(alignment: .leading, spacing: 8) {
            Text("Winter Outlook").font(.headline).accessibilityAddTraits(.isHeader)
            layout {
                ForEach(periods, id: \.day.number) { period in
                    let isSelected = period.identity == selected
                    let accent = period.day.overall.severity?.impactColorFamily.awarenessAccent ?? .secondary
                    Button {
                        if !isSelected { onSelect(period.identity) }
                    } label: {
                        tile(title: Text(period.label), classification: Text(period.day.detailOutlookClassification),
                             accent: accent)
                        .overlay {
                            RoundedRectangle(cornerRadius: SkyAwareRadius.card)
                                .fill(.primary.opacity(isSelected ? 0.07 : 0))
                                .animation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: -0.08),
                                           value: isSelected)
                                .allowsHitTesting(false)
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: SkyAwareRadius.card)
                                .strokeBorder(.primary.opacity(isSelected ? 0.8 : 0), lineWidth: 2)
                                .animation(nil, value: isSelected)
                                .allowsHitTesting(false)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(SkyAwarePressableButtonStyle(
                        cornerRadius: SkyAwareRadius.card, pressedScale: reduceMotion ? 1 : 0.985
                    ))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("winter-outlook-day-\(period.day.number)")
                }
                ForEach(periods.count..<3, id: \.self) { position in
                    tile(title: Text("Forecast"), classification: Text("Unavailable"), accent: .secondary)
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Forecast period unavailable")
                        .accessibilityIdentifier("winter-outlook-unavailable-\(position + 1)")
                }
            }
        }
    }

    private func tile(title: Text, classification: Text, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            title.font(.subheadline.weight(.semibold))
            Capsule().fill(accent).frame(height: 3).accessibilityHidden(true)
            classification.font(.footnote.weight(.medium))
        }
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(10)
        .cardBackground(cornerRadius: SkyAwareRadius.card)
    }
}

private struct WinterImpactComponentRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    let component: WinterImpactsPresentation.Product
    let day: WinterImpactsPresentation.Day
    let timeZone: TimeZone?

    private var icon: String {
        switch component.product {
        case .snowAmount: "snowflake"
        case .snowLoad: "tree"
        case .iceAccumulation: "drop"
        case .blowingSnow: "wind.snow"
        case .overallImpact: "snowflake"
        }
    }

    var body: some View {
        let accent = component.severity?.impactColorFamily.awarenessAccent ?? .winterForecastSupporting
        let classification = Text(component.detailClassification)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(component.severity == nil ? Color.winterForecastSupporting : .primary)
            .accessibilityIdentifier("winter-classification-\(component.product.rawValue)")
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        layout {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(accent)
                .frame(minWidth: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                let name = Text(component.name).font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        name
                        Spacer(minLength: 0)
                        classification
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        name
                        classification
                    }
                }
                if let meaning = component.meaning {
                    Text(meaning).font(.footnote).foregroundStyle(Color.winterForecastSupporting)
                }
                if component.impact == .noMatchUnknownApplicability, let explanation = component.sourceInterpretation {
                    Text(explanation).font(.footnote).foregroundStyle(Color.winterForecastSupporting)
                }
                if day.componentHasHigherImpact(component) {
                    Text("Higher impact than Overall for this period.").font(.footnote).foregroundStyle(Color.winterForecastSupporting)
                }
                if let interval = day.detailComponentWindow(component) {
                    let validity = WinterImpactsPresentation.ForecastWindow(interval: interval)
                        .absoluteLabel(timeZone: timeZone)
                    Text("Component window · \(validity)")
                        .font(.footnote).foregroundStyle(Color.winterForecastSupporting)
                        .accessibilityIdentifier("winter-component-window-\(component.product.rawValue)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 10)
    }
}

private struct WinterForecastInformation: View {
    let day: WinterImpactsPresentation.Day
    let timeZone: TimeZone?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Forecast Information").font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10) {
                if let interval = day.detailOverallWindow {
                    let validity = WinterImpactsPresentation.ForecastWindow(interval: interval)
                        .absoluteLabel(timeZone: timeZone)
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(day.overall.impact == .expired ? "Ended Overall forecast window" : "Overall forecast window")
                                .foregroundStyle(Color.winterForecastSupporting)
                            Text(validity).accessibilityIdentifier("winter-overall-validity")
                        }
                    } icon: {
                        Image(systemName: "calendar").accessibilityHidden(true)
                    }
                } else {
                    Label("Overall forecast window unavailable", systemImage: "calendar")
                        .foregroundStyle(Color.winterForecastSupporting)
                }
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text("[NOAA Weather Prediction Center](https://www.wpc.ncep.noaa.gov/wwd/wssi/wssi.php)")
                        .underline()
                    Text("Winter Storm Severity Index (WSSI)").foregroundStyle(Color.winterForecastSupporting)
                }
                Divider()
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("WSSI · Day \(day.number)").fontWeight(.semibold)
                            .accessibilityIdentifier("winter-source-day")
                        ForEach([day.overall] + day.components, id: \.product) { product in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(product.name).fontWeight(.semibold)
                                if let revision = product.revision, let interval = product.sourceInterval {
                                    let format = WinterImpactsPresentation.ForecastWindow.absoluteFormat(timeZone: timeZone)
                                    Text("Issued \(revision.issuedAt.formatted(format))")
                                    if interval != day.detailOverallWindow {
                                        Text(WinterImpactsPresentation.ForecastWindow(interval: interval)
                                            .absoluteLabel(timeZone: timeZone))
                                    }
                                } else {
                                    Text("No accepted source revision.")
                                }
                                if let explanation = product.sourceInterpretation {
                                    Text(explanation)
                                }
                            }
                            .foregroundStyle(Color.winterForecastSupporting)
                        }
                    }
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("Source details")
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(.rect)
                }
            }
            .font(.subheadline)
            .tint(.primary)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardBackground(cornerRadius: SkyAwareRadius.card)
        }
    }
}

extension Color {
    static let winterForecastSupporting = Color(uiColor: UIColor { traits in
        let label = UIColor.label.resolvedColor(with: traits)
        return traits.accessibilityContrast == .high ? label : label.withAlphaComponent(0.78)
    })
}

struct TodayWinterImpactsInputs {
    enum ReadTarget: Equatable {
        case point(WSSIAcceptedAssessment.Location)
        case awaitingPoint
        case unavailable
    }

    struct AssessmentRead {
        fileprivate let id = UUID()
        let point: WSSIAcceptedAssessment.Location
    }

    let accepted: Binding<WSSIAcceptedAssessment?>
    let refreshActive: Binding<Bool>
    let locationAt: (Date) -> WSSIAcceptedAssessment.Location?
    let locationExpiry: () -> Date?
    let isEnabled: () -> Bool
    var stationarySinceAt: (Date) -> Date? = { _ in nil }
    var allowsAssessment: (WSSIAcceptedAssessment) -> Bool = { _ in true }
    var historicalCutoffAt: (Date) -> Date? = { _ in nil }
    var restoringPointAt: (Date) -> WSSIAcceptedAssessment.Location? = { _ in nil }

    var assessmentRead: Binding<AssessmentRead?> = .constant(nil)
    var failedAssessmentPoint: Binding<WSSIAcceptedAssessment.Location?> = .constant(nil)
    var canReadAssessment = true

    @MainActor
    func readTarget(at time: Date, session: LocationSession?) -> ReadTarget {
        guard isEnabled(), canReadAssessment, let session else { return .unavailable }
        if let point = locationAt(time) { return .point(point) }
        if case .failed = session.startupState { return .unavailable }
        // Keep the accepted value dormant until an admitted restoration can use its structure.
        return session.acceptedLocationForPresentation == nil ? .unavailable : .awaitingPoint
    }

    @MainActor
    static func restoringLocation(in session: LocationSession?, at time: Date, foreground: Bool) -> LocationSnapshot? {
        guard let session, session.expiredAssessmentPoint(at: time, foreground: foreground) == .restoring
        else { return nil }
        return session.acceptedLocationForPresentation
    }

    @MainActor
    func beginReading(_ target: ReadTarget) -> WSSIAcceptedAssessment.Location? {
        if case .point(let point) = target { return point }
        if target == .unavailable { accepted.wrappedValue = nil }
        failedAssessmentPoint.wrappedValue = nil
        return nil
    }

    @MainActor
    func readAssessment(
        for point: WSSIAcceptedAssessment.Location, now: () -> Date = { .now }, reduceMotion: Bool,
        read: () async throws -> WSSIAcceptedAssessment?
    ) async {
        guard !Task.isCancelled, locationAt(now()) == point else { return }
        do {
            let update = try await whileAssessing(point, read: read)
            let settledAt = now()
            guard !Task.isCancelled, locationAt(settledAt) == point else { return }
            // A held or invalidated read leaves the current presentation in place.
            guard let update, update.location == point, allowsAssessment(update) else { return }
            failedAssessmentPoint.wrappedValue = nil
            presentAccepted(update, at: settledAt, reduceMotion: reduceMotion)
        } catch {
            guard !Task.isCancelled, locationAt(now()) == point else { return }
            failedAssessmentPoint.wrappedValue = point
            if accepted.wrappedValue?.location != point { accepted.wrappedValue = nil }
        }
    }

    @MainActor
    func whileAssessing(
        _ point: WSSIAcceptedAssessment.Location,
        read: () async throws -> WSSIAcceptedAssessment?
    ) async rethrows -> WSSIAcceptedAssessment? {
        let attempt = AssessmentRead(point: point)
        assessmentRead.wrappedValue = attempt
        // A held retry does not inherit an earlier attempt's terminal outcome.
        if failedAssessmentPoint.wrappedValue == point { failedAssessmentPoint.wrappedValue = nil }
        defer {
            if assessmentRead.wrappedValue?.id == attempt.id { assessmentRead.wrappedValue = nil }
        }
        return try await read()
    }

    func emptyOutlookTitle(_ projection: WinterImpactsPresentation, at time: Date) -> LocalizedStringResource {
        if showsResolvingRail(projection, at: time) ||
            (isEnabled() && projection.location == nil &&
             assessmentRead.wrappedValue.map { $0.point == locationAt(time) } == true) {
            return "Assessing winter impacts…"
        }
        return projection.outlookUnavailableTitle
    }

    /// Initial exact-point reconciliation counts before the task starts. Routine refresh with
    /// applicable evidence does not. Rail absence alone cannot tell these cases apart.
    func isAssessmentPending(_ projection: WinterImpactsPresentation, at time: Date) -> Bool {
        guard isEnabled(), canReadAssessment, let point = locationAt(time),
              projection.location == nil || projection.isHistorical else { return false }
        return assessmentRead.wrappedValue?.point == point || failedAssessmentPoint.wrappedValue != point
    }

    /// Keep the section recognizable without publishing weather from an inapplicable observation.
    func showsResolvingRail(_ projection: WinterImpactsPresentation, at time: Date) -> Bool {
        guard isEnabled(), canReadAssessment, projection.location == nil,
              let retained = applicableAssessment else { return false }
        let assessed = retained.location
        func sameStationaryPoint(_ point: WSSIAcceptedAssessment.Location) -> Bool {
            point.point == assessed.point && point.h3Cell == assessed.h3Cell &&
                stationarySinceAt(time).map { $0 <= assessed.observedAt } == true
        }
        if let point = locationAt(time) {
            guard isAssessmentPending(projection, at: time), assessed.observedAt < point.observedAt,
                  point.h3Cell == assessed.h3Cell,
                  sameStationaryPoint(point) || historicalCutoffAt(time).map({ $0 <= assessed.observedAt }) == true
            else { return false }
        } else {
            guard let previous = restoringPointAt(time),
                  previous == assessed || (assessed.observedAt < previous.observedAt && sameStationaryPoint(previous))
            else { return false }
        }
        return WinterImpactsPresentation.hasRelevantSource(in: retained, at: time)
    }

    private var applicableAssessment: WSSIAcceptedAssessment? {
        guard let assessment = accepted.wrappedValue, allowsAssessment(assessment) else { return nil }
        return assessment
    }

    var revisions: [WSSIAcceptedRevision] {
        applicableAssessment?.periods.compactMap { $0.assessment.revision } ?? []
    }

    var locationDeadlines: [Date] {
        let assessedExpiry = applicableAssessment.map { WinterImpactsPresentation.observationExpiry($0.location) }
        return [locationExpiry(), assessedExpiry].compactMap { $0 }
    }

    func projection(at time: Date) -> WinterImpactsPresentation {
        .init(
            accepted: applicableAssessment, currentLocation: locationAt(time), enabled: isEnabled(), at: time,
            stationarySince: stationarySinceAt(time), historicalCutoff: historicalCutoffAt(time)
        )
    }

    func display(at time: Date, timeZone: TimeZone?, openDetail: @escaping (Int) -> Void) -> TodayWinterImpactsDisplay {
        let projection = projection(at: time)
        return .init(
            projection: projection, refreshActive: refreshActive.wrappedValue, time: time, timeZone: timeZone,
            openDetail: openDetail, isAssessmentPending: isAssessmentPending(projection, at: time),
            showsResolvingRail: showsResolvingRail(projection, at: time)
        )
    }

    func presentAccepted(_ update: WSSIAcceptedAssessment, at now: Date = .now, reduceMotion: Bool) {
        let previous = projection(at: now)
        let updated = WinterImpactsPresentation(
            accepted: update, currentLocation: locationAt(now), enabled: isEnabled(), at: now
        )
        // A departing supporting rail leaves room for the following sections to settle.
        // Growth and hero replacement need their full layout on the first frame.
        let retractsSupportingRail = previous.location?.point == update.location.point && updated.location != nil
            && previous.heroDay == nil && previous.railDay(winterOwnsHero: false) != nil
            && updated.railDay(winterOwnsHero: false) == nil
        withAnimation(!reduceMotion && retractsSupportingRail ? .smooth(duration: 0.33) : nil) {
            accepted.wrappedValue = update
        }
    }
}

extension EnvironmentValues {
    @Entry var todayWinterImpacts: TodayWinterImpactsInputs? = nil
}

/// Owns the accepted assessment for the lifetime of Today's navigation stack.
struct TodayWinterImpactsScope: ViewModifier {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LocationSession.self) private var locationSession: LocationSession?
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(WinterImpactsPreference.enabledKey, store: UserDefaults.shared) private var choice: Bool?
    @State private var accepted: WSSIAcceptedAssessment?
    @State private var refreshActive = false
    @State private var assessmentRead: TodayWinterImpactsInputs.AssessmentRead?
    @State private var failedAssessmentPoint: WSSIAcceptedAssessment.Location?

    func body(content: Content) -> some View {
        let inputs = TodayWinterImpactsInputs(
            accepted: $accepted, refreshActive: $refreshActive, locationAt: currentLocation(at:),
            locationExpiry: { locationSession?.acceptedPointExpiresAt }, isEnabled: { choice == true },
            stationarySinceAt: { time in
                guard let locationSession else { return nil }
                return locationSession.stationaryEvidenceStart(
                    for: locationSession.acceptedCurrentPoint(at: time) ?? restoringLocation(at: time)
                )
            },
            allowsAssessment: { dependencies.wssi?.allowsPresentation(of: $0) == true },
            historicalCutoffAt: { locationSession?.historicalContextCutoff(at: $0) },
            restoringPointAt: { restoringLocation(at: $0).flatMap(WSSIAcceptedAssessment.Location.init) },
            assessmentRead: $assessmentRead, failedAssessmentPoint: $failedAssessmentPoint,
            canReadAssessment: dependencies.wssi != nil
        )
        let target = inputs.readTarget(at: .now, session: locationSession)
        content
            .environment(\.todayWinterImpacts, inputs)
            .task {
                refreshActive = false
                guard let service = dependencies.wssi else { return }
                for await active in await service.refreshActivityUpdates() {
                    guard !Task.isCancelled else { return }
                    refreshActive = active
                }
            }
            .task(id: target) {
                guard !Task.isCancelled else { return }
                guard let point = inputs.beginReading(target), let service = dependencies.wssi else { return }
                for await _ in await service.assessmentUpdates() {
                    guard !Task.isCancelled, currentLocation(at: .now) == point else { return }
                    await inputs.readAssessment(for: point, reduceMotion: reduceMotion) {
                        try await service.presentationAssessment(at: .now, replacing: accepted)
                    }
                }
            }
    }

    private func currentLocation(at time: Date) -> WSSIAcceptedAssessment.Location? {
        guard choice == true else { return nil }
        return locationSession?.acceptedCurrentPoint(at: time).flatMap(WSSIAcceptedAssessment.Location.init)
    }

    private func restoringLocation(at time: Date) -> LocationSnapshot? {
        TodayWinterImpactsInputs.restoringLocation(in: locationSession, at: time, foreground: scenePhase == .active)
    }
}

struct TodayWinterImpactsDisplay {
    let projection: WinterImpactsPresentation
    let refreshActive: Bool
    let time: Date
    let timeZone: TimeZone?
    let openDetail: (Int) -> Void
    var isAssessmentPending = false
    var showsResolvingRail = false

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
            let revisions = inputs.revisions
            let dates = revisions.flatMap { [$0.validFrom, $0.validTo] } + inputs.locationDeadlines
            let midnights = timeZone.map {
                WinterImpactsPresentation.ForecastWindow.calendarBoundaries(
                    after: now, before: revisions.map(\.validTo).max() ?? now, timeZone: $0
                )
            } ?? []

            TimelineView(.explicit([now] + Set((dates + midnights).filter { $0 > now }).sorted())) { context in
                awareness(inputs.display(at: max(context.date, .now), timeZone: timeZone) { selectedDay = $0 })
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                clockChange = .now
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                clockChange = .now
            }
            .navigationDestination(item: $selectedDay) { _ in
                WinterImpactsDetailView(inputs: inputs, timeZone: timeZone)
            }
        } else {
            awareness(nil)
        }
    }
}

struct WinterImpactsRailButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastRailLayout: RailLayout?

    let winter: TodayWinterImpactsDisplay
    let winterOwnsHero: Bool
    private let restingVerticalPadding: CGFloat = 13

    private struct RailLayout: Equatable {
        let height: CGFloat
        let topSpacing: CGFloat
    }

    var body: some View {
        let day = winter.projection.railDay(winterOwnsHero: winterOwnsHero)
        let railProduct = day?.railProduct
        let animatesRail = !reduceMotion && winter.projection.location != nil
        KeyframeAnimator(initialValue: CGFloat(1), trigger: railProduct != nil || winter.showsResolvingRail) { progress in
            if let day, let railProduct {
                let remaining = animatesRail ? 1 - progress : 0
                let verticalPadding = restingVerticalPadding - 11 * remaining
                let topSpacing = 16 - 11 * remaining
                button(for: day, timing: winter.timing(for: railProduct.sourceInterval),
                       verticalPadding: verticalPadding,
                       accentOpacity: winterOwnsHero ? 1 - 0.65 * remaining : 1)
                    .onGeometryChange(for: RailLayout.self) { geometry in
                        RailLayout(height: geometry.size.height, topSpacing: topSpacing)
                    } action: { layout in
                        lastRailLayout = layout
                    }
                    .padding(.top, topSpacing)
                    .transition(.identity)
            } else if winter.showsResolvingRail {
                resolvingRail
                    .padding(.top, 16)
                    .transition(.identity)
            } else if animatesRail, let lastRailLayout, progress < 1 {
                // Retain only the measured space for the decorative exit. Weather and its tap target leave immediately.
                let remaining = 1 - progress
                railSurface
                    .frame(height: lastRailLayout.height * remaining)
                    .opacity(remaining)
                    .padding(.top, lastRailLayout.topSpacing * remaining)
                    .transition(.identity)
            }
        } keyframes: { _ in
            MoveKeyframe(animatesRail ? 0 : 1)
            SpringKeyframe(1, duration: 0.36, spring: .smooth(duration: 0.36))
        }
    }

    private var railSurface: some View {
        let shape = RoundedRectangle(cornerRadius: SkyAwareRadius.large, style: .continuous)
        return shape.fill(TodaySurfaceStyle.content(for: colorScheme))
            .overlay {
                shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.14 : 0.08), lineWidth: 1)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var resolvingRail: some View {
        VStack(alignment: .leading, spacing: 4) {
            heading(accent: .secondary, isHistorical: false)
            Text("Assessing winter impacts…")
                .font(.subheadline)
                .todaySupportingText()
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 32)
        .padding(.trailing, 16)
        .padding(.vertical, restingVerticalPadding)
        .background { railSurface }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("summary-winter-impacts-resolving")
    }

    private func heading(accent: Color, isHistorical: Bool) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 8) {
            Label {
                Text(isHistorical ? "Winter Impacts · Previous location" : "Winter Impacts")
                    .todaySupportingText()
            } icon: {
                Image(systemName: "snowflake")
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
            }
            .font(.footnote.weight(.medium))
            TodayActivityDot(
                isActive: winter.refreshActive,
                accessibilityLabel: "Refreshing Winter Impacts"
            )
        }
    }

    private func button(
        for day: WinterImpactsPresentation.Day, timing: String?, verticalPadding: CGFloat, accentOpacity: Double
    ) -> some View {
        let colorFamily = day.overall.severity?.impactColorFamily
        let accent = colorFamily?.awarenessAccent ?? .secondary
        let headline = day.railHeadline
        let hazards = day.railComponents.map { component in
            if day.requiresComponentSeverity(component), let severity = component.severity {
                return String(localized: "\(component.name) (\(severity.classification))")
            }
            return String(localized: component.name)
        }
        let displayedImpacts = [headline.map { String(localized: $0) } ?? ""] + hazards
        let lookahead = winter.projection.laterImpact(after: day)
        let shape = RoundedRectangle(cornerRadius: SkyAwareRadius.large, style: .continuous)

        return Button {
            winter.openDetail(day.number)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    heading(accent: accent, isHistorical: winter.projection.isHistorical)
                    if let headline { Text(headline).font(.headline) }
                    if !hazards.isEmpty {
                        Text(hazards.joined(separator: " · "))
                            .font(winterOwnsHero ? .subheadline.weight(.semibold) : .subheadline)
                    }
                    if day.hasPeriodAlignedNoImpactConflict {
                        Text("Overall indicates No Impact.")
                            .font(.caption)
                            .todaySupportingText()
                    }
                    if let timing {
                        Text(timing).font(.caption).todaySupportingText()
                    }
                    if let lookahead, let severity = lookahead.day.overall.severity,
                       let laterTiming = winter.timing(for: lookahead.day.overall.sourceInterval) {
                        Label {
                            Text(lookahead.isHigher
                                 ? "Higher impact: \(severity.headline) · \(laterTiming)"
                                 : "Later: \(severity.headline) · \(laterTiming)")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: lookahead.isHigher ? "arrow.up.right" : "clock")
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
            .contentTransition(.identity)
            .multilineTextAlignment(.leading)
            .padding(.leading, 32)
            .padding(.trailing, 16)
            .padding(.vertical, verticalPadding)
            .frame(minHeight: 44)
            .background {
                railSurface
                    .overlay {
                        AwarenessSemanticTint(accent: colorFamily?.awarenessBackgroundTint ?? .clear, isQuiet: false)
                            .opacity(accentOpacity)
                            .animation(SkyAwareMotion.message(reduceMotion), value: colorFamily)
                            .geometryGroup()
                    }
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(accent)
                            .opacity(accentOpacity)
                            .frame(width: 5)
                            .padding(.leading, 12)
                            .padding(.vertical, 12)
                            .accessibilityHidden(true)
                    }
                    .clipShape(shape)
            }
            .contentShape(shape)
        }
        .buttonStyle(SkyAwarePressableButtonStyle(cornerRadius: SkyAwareRadius.large, pressedScale: 0.992,
                                                 pressedOverlayOpacity: 0.06))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the winter forecast details.")
        .accessibilityIdentifier("summary-winter-impacts-rail")
        .keyframeAnimator(initialValue: CGFloat.zero, trigger: displayedImpacts) { content, offset in
            content.offset(y: offset)
        } keyframes: { _ in
            MoveKeyframe(reduceMotion ? 0 : -5)
            SpringKeyframe(0, duration: 0.30, spring: .smooth(duration: 0.30))
        }
        .transition(.identity)
    }
}

extension WSSISeverity.ImpactColorFamily {
    var awarenessAccent: Color { awarenessColor(forBackground: false) }

    var awarenessBackgroundTint: Color { awarenessColor(forBackground: true) }

    private func awarenessColor(forBackground: Bool) -> Color {
        Color(uiColor: UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark
            switch self {
            case .blueGray: return dark ? UIColor(red: 0.57, green: 0.69, blue: 0.80, alpha: 1)
                : UIColor(red: 0.29, green: 0.42, blue: 0.54, alpha: 1)
            case .yellow:
                if dark { return UIColor(red: 0.87, green: 0.79, blue: 0.40, alpha: 1) }
                // The light gradient uses a softer gold so the accent can stay readable.
                return forBackground
                    ? UIColor(red: 0.95, green: 0.85, blue: 0.25, alpha: 1)
                    : UIColor(red: 0.51, green: 0.465, blue: 0.005, alpha: 1)
            case .orange: return dark ? .systemOrange : UIColor(red: 0.71, green: 0.31, blue: 0.05, alpha: 1)
            case .red: return dark ? .systemRed : UIColor(red: 0.72, green: 0.20, blue: 0.25, alpha: 1)
            case .purple: return dark ? .systemPurple : UIColor(red: 0.49, green: 0.27, blue: 0.66, alpha: 1)
            }
        })
    }
}

#if DEBUG
struct WinterImpactsDetailFixture: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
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
    @State private var calibrationWarning = false
    @State private var calibrationTime = Date.now
    @State private var reassessmentArmed = false
    @State private var resolvedPlacemark = false
    @State private var resolvedFire = false

    private var reassessmentScenario: String? {
        ProcessInfo.processInfo.environment["UI_TESTS_LOCATION_REASSESSMENT"]
    }

    private var reassessmentLocation: WSSIAcceptedAssessment.Location {
        .init(point: .init(latitude: moved ? 39.0001 : 39, longitude: -105), h3Cell: location.h3Cell,
              observedAt: moved ? calibrationTime + 1 : calibrationTime)
    }

    private var calibratesMotion: Bool {
        ProcessInfo.processInfo.environment["UI_TESTS_WINTER_IMPACTS_CALIBRATION"] == "1"
    }

    private var heroDay: Int? {
        ProcessInfo.processInfo.environment["UI_TESTS_WINTER_IMPACTS_HERO_DAY"].flatMap(Int.init)
    }

    var body: some View {
        let railFixture = ProcessInfo.processInfo.environment["UI_TESTS_WINTER_IMPACTS_RAIL"] == "1"
        let now = Date.now
        let retainedWindowShift: TimeInterval = railFixture ? 0 : -7_200
        let dayTwo = [
            period(2, .overallImpact, .noMatchUnknownApplicability, now: now, windowShift: retainedWindowShift),
            period(2, .snowAmount, .match(.major), now: now),
            period(2, .snowLoad, .noImpact, now: now, windowShift: retainedWindowShift)
        ]
        let status: WSSIAcceptedAssessment.RefreshStatus = offline
            ? .notAttempted : .manifestFailed(.httpStatus(503, retryAfterSeconds: nil))

        Group {
            if reassessmentScenario != nil {
                railToday
                    .task { resolveReassessmentWinter() }
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .active, reassessmentArmed {
                            reassessmentArmed = false
                            moved = true
                        }
                    }
            } else if ProcessInfo.processInfo.environment["UI_TESTS_WINTER_IMPACTS_ROLLOVER"] == "1" {
                NavigationStack {
                    NavigationLink("Open rollover forecast") {
                        if let liveAssessment {
                            WinterImpactsDetailView(
                                accepted: liveAssessment, currentLocation: location,
                                enabled: true, timeZone: .gmt
                            )
                        } else {
                            ProgressView().task {
                                let opened = Date.now
                                liveAssessment = .init(location: location, periods: [
                                    period(1, .overallImpact, .match(.major), now: opened, duration: 3_615),
                                    period(2, .overallImpact, .match(.minor), now: opened)
                                ], refreshStatus: status)
                            }
                        }
                    }
                }
            } else if calibratesMotion {
                railToday.task { setCalibrationForecast(.minor) }
            } else if railFixture {
                railToday
                    .task {
                        let periods = heroDay.map { day in
                            let now = Date.now
                            let ongoing = day == 2 ? [period(1, .overallImpact, .noImpact, now: now)] : []
                            return ongoing + [
                                period(day, .overallImpact, .match(day == 1 ? .moderate : .major), now: now),
                                period(day, .snowAmount, .match(day == 1 ? .major : .minor), now: now),
                                period(3, .overallImpact, .match(day == 1 ? .extreme : .moderate), now: now)
                            ]
                        } ?? (dayTwo + [period(3, .overallImpact, .match(.minor), now: now)])
                        liveAssessment = .init(location: location, periods: periods, refreshStatus: status)
                    }
            } else {
                let accepted = WSSIAcceptedAssessment(location: location, periods: dayTwo + [
                    period(1, .overallImpact, .match(.moderate), now: now),
                    period(1, .snowLoad, .match(.winterWeatherArea), now: now),
                    period(1, .iceAccumulation, .noMatchUnknownApplicability, now: now, windowShift: 7200),
                    period(1, .blowingSnow, .match(.major), now: now),
                    period(3, .overallImpact, .match(.major), expired: true, now: now),
                    period(3, .blowingSnow, .match(.major), expired: true, now: now)
                ], refreshStatus: status)
                NavigationStack {
                    NavigationLink("Open Winter Impacts") {
                        WinterImpactsDetailView(
                            accepted: accepted, currentLocation: location, enabled: true, timeZone: .gmt
                        )
                    }
                }
            }
        }
        .environment(connectivity)
    }

    private var railToday: some View {
        let alerts = fixtureAlerts
        let testingReassessment = reassessmentScenario != nil
        let calm = calmForecast || calibratesMotion || testingReassessment
        let firePending = testingReassessment && moved && !resolvedFire
        let placePending = testingReassessment && moved && !resolvedPlacemark
        let crossed = reassessmentScenario == "crossing"
        return VStack(spacing: 0) {
            NavigationStack {
                ScrollView {
                    SummaryView(
                        locationDisplayName: placePending ? "Last resolved · Test area" :
                            (moved && resolvedPlacemark && crossed ? "New test area" : "Test area"),
                        stormRisk: calm ? .allClear : .enhanced,
                        severeRisk: calm ? .allClear : .tornado(probability: 0.10),
                        fireRisk: firePending || !hasFireAssessment ? nil :
                            (moved && resolvedFire && crossed ? .critical : (calm ? .clear : .elevated)),
                        previousFireRisk: firePending ? .clear : nil,
                        alerts: alerts,
                        locationTimeZone: .gmt,
                        todayContentState: .current,
                        localAlertsDisplayState: .current(
                            content: calibratesMotion && alerts.isEmpty ? .empty : .populated, source: .cached
                        ),
                        readinessState: missingRegionContext ? .locationUnavailable : .ready,
                        resolutionState: .init(), showsOfflineToken: offline,
                        onOpenMapLayer: { _ in }, onOpenAlerts: {}, onOpenOutlooks: {}
                    )
                    .toolbar(.hidden, for: .navigationBar)
                }
                .accessibilityIdentifier("summary-scroll")
            }
            .environment(\.todayWinterImpacts, railInputs)

            Group {
                if testingReassessment {
                    reassessmentControls
                } else if calibratesMotion {
                    calibrationControls
                } else {
                    railControls
                }
            }
            .font(.caption)
            .dynamicTypeSize(.medium)
            .padding(6)
            .frame(maxWidth: .infinity)
            .background(.background)
        }
    }

    private var fixtureAlerts: [AlertDTO] {
        if reassessmentScenario != nil { return moved ? [warning] : [watch] }
        if calibratesMotion {
            return calibrationWarning ? [alert(title: "Severe Thunderstorm Warning", at: calibrationTime)] : []
        }
        return heroDay == nil ? [warning] : Array([watch, warning].prefix(alertCount))
    }

    private var railInputs: TodayWinterImpactsInputs {
        .init(
            accepted: $liveAssessment,
            refreshActive: $refreshActive,
            locationAt: { _ in
                if reassessmentScenario != nil { return reassessmentLocation }
                return moved ? .init(point: .init(latitude: 38, longitude: -105), h3Cell: 2, observedAt: .now) : location
            },
            locationExpiry: { nil },
            isEnabled: { true },
            historicalCutoffAt: { _ in reassessmentScenario == nil ? nil : calibrationTime }
        )
    }

    private var reassessmentControls: some View {
        HStack {
            if moved {
                Button("Resolve place") { resolvedPlacemark = true }
                Button("Resolve Fire") { resolvedFire = true }
                Button("Resolve winter", action: resolveReassessmentWinter)
            } else {
                Button("Arm reassessment") { reassessmentArmed = true }
                    .accessibilityValue(reduceMotion ? "Reduce Motion on" : "Reduce Motion off")
            }
        }
    }

    private func resolveReassessmentWinter() {
        let impact: WSSIPointAssessment.Impact = moved && reassessmentScenario == "crossing"
            ? .noMatchUnknownApplicability : .match(.major)
        let updated = WSSIAcceptedAssessment(
            location: reassessmentLocation, periods: [period(1, .overallImpact, impact, now: calibrationTime)],
            refreshStatus: .notAttempted
        )
        railInputs.presentAccepted(updated, reduceMotion: reduceMotion)
    }

    private var railControls: some View {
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
                    periods.append(period(2, .overallImpact, .noImpact, now: now))
                }
                let updated = WSSIAcceptedAssessment(location: location, periods: periods, refreshStatus: .reconciled([]))
                railInputs.presentAccepted(updated, reduceMotion: reduceMotion)
            }
            Button("Move outside forecast") { moved = true }
        }
    }

    private var calibrationControls: some View {
        VStack(spacing: 4) {
            HStack {
                Button("Accept Minor") { setCalibrationForecast(.minor) }
                    .accessibilityValue(reduceMotion ? "Reduce Motion on" : "Reduce Motion off")
                Button("Accept Major") { setCalibrationForecast(.major) }
                Button("Accept No Impact") { setCalibrationForecast(nil) }
            }
            HStack {
                Button("Toggle refresh") { refreshActive.toggle() }
                Button("Toggle warning") { calibrationWarning.toggle() }
            }
        }
        .buttonStyle(.bordered)
    }

    private func setCalibrationForecast(_ severity: WSSISeverity?) {
        let time = calibrationTime
        let overall: WSSIPointAssessment.Impact = severity.map { .match($0) } ?? .noImpact
        var periods = [period(1, .overallImpact, overall, now: time)]
        if let severity {
            periods.append(period(1, .snowAmount, .match(severity), now: time))
            periods.append(period(2, .overallImpact, .match(.minor), now: time))
            if severity == .major {
                periods.append(period(1, .snowLoad, .match(.moderate), now: time))
                periods.append(period(1, .iceAccumulation, .match(.moderate), now: time))
                periods.append(period(1, .blowingSnow, .match(.moderate), now: time))
            }
        }
        periods.append(period(3, .overallImpact, .match(.major), expired: true, now: time))
        let updated = WSSIAcceptedAssessment(location: location, periods: periods, refreshStatus: .reconciled([]))
        railInputs.presentAccepted(updated, reduceMotion: reduceMotion)
    }

    private var warning: AlertDTO { alert(title: "Severe Thunderstorm Warning") }
    private var watch: AlertDTO { alert(title: "Tornado Watch") }

    private func alert(title: String, at time: Date = .now) -> AlertDTO {
        AlertDTO(
            id: title, messageId: title, currentRevisionSent: time,
            title: title, headline: "A severe thunderstorm is nearby.",
            issued: time - 900, expires: time + 3_600, ends: time + 3_600,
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
        expired: Bool = false, now: Date = .now, windowShift: TimeInterval = 0, duration: TimeInterval = 86_400
    ) -> WSSIAcceptedAssessment.Period {
        let start = (expired ? now - 172_800 : now + Double(day - 1) * 86_400 - 3_600) + windowShift
        return .init(assessment: .init(
            product: product, day: day, point: location.point,
            revision: .init(
                revision: UUID(), issuedAt: min(now, start) - 3600 - windowShift,
                validFrom: start, validTo: start + duration,
                gisFileDate: nil, gisIngestDate: nil, retrievedAt: .now, geometryPath: "/geometry"
            ),
            validity: expired ? .expired : day == 1 ? .valid : .notYetValid,
            sourceStatus: .available, pollHealth: .successful, impact: impact
        ), coverage: .unknown)
    }
}
#endif
