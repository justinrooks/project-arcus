import Foundation
import SwiftData
import Synchronization

final class WinterImpactsAdmission: Sendable {
    private let state: Mutex<(enabled: Bool, revision: UInt64)>
    init(enabled: Bool) { state = Mutex((enabled, 0)) }
    func update(_ enabled: Bool) { state.withLock { $0 = (enabled, $0.revision &+ 1) } }
    func snapshot() -> (enabled: Bool, revision: UInt64) { state.withLock { $0 } }
}

/// Shared choice state for Settings, onboarding, and discovery.
struct WinterImpactsPreference {
    static let enabledKey = "winterImpactsEnabled"
    static let discoveryDismissedKey = "winterImpactsDiscoveryDismissed"

    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    var choice: Bool? { defaults.object(forKey: Self.enabledKey) as? Bool }
    var isEnabled: Bool { choice ?? false }
    var discoveryDismissed: Bool { defaults.bool(forKey: Self.discoveryDismissedKey) }

    static func offersDiscovery(onboardingComplete: Bool, choice: Bool?, dismissed: Bool) -> Bool {
        onboardingComplete && choice == nil && !dismissed
    }

    fileprivate func setChoice(_ enabled: Bool) { defaults.set(enabled, forKey: Self.enabledKey) }
    func dismissDiscovery() { defaults.set(true, forKey: Self.discoveryDismissedKey) }
}

@MainActor
struct WinterImpactsRuntime {
    let service: WSSIForeground?
    let preference: WinterImpactsPreferenceController

    init(
        defaults: UserDefaults,
        origin: URL?,
        container: ModelContainer,
        makeClient: (URL) -> ForgeWSSIClient = { ForgeWSSIClient(origin: $0) },
        currentLocation: @escaping @MainActor @Sendable () async -> WSSIAcceptedAssessment.Location?
    ) {
        let enabled = WinterImpactsPreference(defaults: defaults).isEnabled
        let admission = WinterImpactsAdmission(enabled: enabled)
        let service = origin.map {
            WSSIForeground(client: makeClient($0), container: container, enabled: enabled, preferenceAdmission: admission, currentLocation: currentLocation)
        }
        self.service = service
        preference = WinterImpactsPreferenceController(defaults: defaults, service: service, admission: admission)
    }
}

/// Serializes explicit user choices so a rapid disable cannot be lost.
@MainActor
final class WinterImpactsPreferenceController {
    let preference: WinterImpactsPreference
    private let service: WSSIForeground?
    private var pending: Task<Void, Never>?
    private var generation: UInt64 = 0
    private let admission: WinterImpactsAdmission?

    init(defaults: UserDefaults, service: WSSIForeground?, admission: WinterImpactsAdmission? = nil) {
        preference = WinterImpactsPreference(defaults: defaults)
        self.service = service
        self.admission = admission
    }

    func setChoice(_ enabled: Bool) {
        let changed = preference.isEnabled != enabled
        preference.setChoice(enabled)
        guard changed else { return }
        admission?.update(enabled)
        let revision = admission?.snapshot().revision
        generation &+= 1
        let command = generation
        let previous = pending
        let service = service
        pending = Task {
            await previous?.value
            if enabled && command != generation { return }
            await service?.setEnabled(enabled, preferenceRevision: revision)
            if enabled && command == generation { await service?.offerRefresh() }
        }
    }

    func waitForPendingChanges() async { await pending?.value }
}

struct WSSIAcceptedAssessment: Sendable {
    struct Location: Equatable, Sendable {
        let point: Coordinate2D
        let h3Cell: Int64
        let observedAt: Date

        init(point: Coordinate2D, h3Cell: Int64, observedAt: Date) {
            self.point = point
            self.h3Cell = h3Cell
            self.observedAt = observedAt
        }

        init?(_ observation: LocationSnapshot) {
            guard let h3Cell = observation.h3Cell else { return nil }
            self.init(point: .init(observation.coordinates), h3Cell: h3Cell, observedAt: observation.timestamp)
        }
    }

    struct Period: Sendable {
        let assessment: WSSIPointAssessment
        let coverage: WSSICoverage
    }

    enum RefreshStatus: Equatable, Sendable {
        case notAttempted
        case manifestFailed(WSSISync.Failure)
        case reconciled([WSSISync.SlotResult])
    }

    let location: Location
    let periods: [Period]
    /// The latest completed local refresh in this admission, independent of the accepted store.
    let refreshStatus: RefreshStatus
    let preferenceRevision: UInt64?
    /// In-memory generation of the periods and local outcome read together by the foreground actor.
    let generation: UInt64?

    init(
        location: Location, periods: [Period], refreshStatus: RefreshStatus,
        preferenceRevision: UInt64? = nil, generation: UInt64? = nil
    ) {
        self.location = location
        self.periods = periods
        self.refreshStatus = refreshStatus
        self.preferenceRevision = preferenceRevision
        self.generation = generation
    }
}

protocol WSSIAssessmentReading: Sendable {
    func assessment(at time: Date) async throws -> WSSIAcceptedAssessment?
}

struct WSSIAcceptedGeometry: Sendable {
    let geometry: WSSIFeatureCollection
    let revision: WSSIAcceptedRevision
    let validity: WSSIValidity
}

protocol WSSIGeometryReading: Sendable {
    func geometry(product: WSSIProduct, day: Int, revision: UUID, at time: Date) async throws -> WSSIAcceptedGeometry?
}

actor WSSIForeground: WSSIAssessmentReading, WSSIGeometryReading {
    private struct PresentationBaseline {
        let admission: UUID
        let preferenceRevision: UInt64?
        let location: WSSIAcceptedAssessment.Location?
        let assessment: WSSIAcceptedAssessment?
    }

    private enum AssessmentPurpose {
        case evidence
        case presentation(replacing: WSSIAcceptedAssessment?)
    }

    private let container: ModelContainer
    private let save: @Sendable (ModelContext) throws -> Void
    private let client: ForgeWSSIClient
    private let preferenceAdmission: WinterImpactsAdmission?
    private let currentLocation: @MainActor @Sendable () async -> WSSIAcceptedAssessment.Location?
    private let waitForBackgroundDeadline: @Sendable (ContinuousClock.Instant) async throws -> Void

    // Lazy initialization on this actor keeps SwiftData's serial executor off the main queue.
    private lazy var sync = WSSISync(
        client: client,
        store: WSSIAcceptedStore(modelContainer: container, save: save, onCommit: { [weak self] in
            await self?.assessmentDidChange()
        })
    )
    private var enabled: Bool
    private var appliedPreferenceRevision: UInt64 = 0
    private var admission = UUID()
    private var refreshStatus: WSSIAcceptedAssessment.RefreshStatus = .notAttempted
    private var assessmentGeneration: UInt64 = 0
    private var assessmentObservers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var activityObservers: [UUID: AsyncStream<Bool>.Continuation] = [:]
    private var publishedActivity = false
    private var refreshActivity: (id: UUID, preferenceRevision: UInt64?, hasStarted: Bool)?
    private var task: Task<Void, Never>?
    private var isBackgroundRefresh = false
    private var isDrainingRefresh = false
    private var offeredWhileCancelling = false
    private var presentationBaseline: PresentationBaseline?

    init(
        client: ForgeWSSIClient,
        container: ModelContainer,
        enabled: Bool = false,
        preferenceAdmission: WinterImpactsAdmission? = nil,
        save: @escaping @Sendable (ModelContext) throws -> Void = { try $0.save() },
        waitForBackgroundDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        },
        currentLocation: @escaping @MainActor @Sendable () async -> WSSIAcceptedAssessment.Location?
    ) {
        self.client = client
        self.container = container
        self.save = save
        self.enabled = enabled
        self.preferenceAdmission = preferenceAdmission
        self.currentLocation = currentLocation
        self.waitForBackgroundDeadline = waitForBackgroundDeadline
    }

    func setEnabled(_ value: Bool, preferenceRevision: UInt64? = nil) {
        if let preferenceRevision { appliedPreferenceRevision = preferenceRevision }
        invalidateAssessments()
        defer { publishActivity() }
        guard enabled != value else { return }
        enabled = value
        admission = UUID()
        if !value {
            refreshStatus = .notAttempted
            offeredWhileCancelling = false
            task?.cancel()
        }
    }

    func offerRefresh() {
        guard enabled, preferenceIsCurrent else { return }
        if let task {
            if isBackgroundRefresh, !isDrainingRefresh { task.cancel() }
            offeredWhileCancelling = task.isCancelled || isDrainingRefresh
            publishActivity()
            return
        }
        startRefresh(background: nil)
    }

    func refreshInBackground(using budget: BackgroundRefreshBudget) async {
        guard enabled, preferenceIsCurrent, task == nil, !Task.isCancelled, ContinuousClock.now < budget.workDeadline else { return }
        let context = BackgroundRefreshExecutionContext(budget: budget)
        let refresh = startRefresh(background: context)
        let waitForBackgroundDeadline = waitForBackgroundDeadline
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await refresh.value }
                group.addTask {
                    do {
                        try await waitForBackgroundDeadline(budget.workDeadline)
                        try Task.checkCancellation()
                        refresh.cancel()
                        await self.publishActivity()
                    } catch {
                        // The refresh or the enclosing BG task finished first.
                    }
                }
                await group.next()
                group.cancelAll()
            }
        } onCancel: {
            refresh.cancel()
            Task { await self.publishActivity() }
        }
    }

    @discardableResult
    private func startRefresh(background context: BackgroundRefreshExecutionContext?) -> Task<Void, Never> {
        isBackgroundRefresh = context != nil
        let admitted = admission
        let preferenceRevision = preferenceAdmission?.snapshot().revision
        let refreshID = UUID()
        refreshActivity = (refreshID, preferenceRevision, false)
        let onWorkloadStart: @Sendable () async -> Bool = { [weak self] in
            await self?.beginWorkload(refreshID, admitted: admitted, preferenceRevision: preferenceRevision) ?? false
        }
        let refresh = Task {
            let outcome = await BackgroundRefreshExecutionContext.$current.withValue(context) {
                await HTTPExecutionMode.$current.withValue(context == nil ? .foreground : .background) {
                    await sync.refresh(
                        enabled: !Task.isCancelled && preferenceIsCurrent
                            && preferenceRevision == preferenceAdmission?.snapshot().revision,
                        onWorkloadStart: onWorkloadStart
                    )
                }
            }
            let withinBudget = context.map { ContinuousClock.now < $0.budget.workDeadline } ?? true
            if admitted == admission, preferenceRevision == preferenceAdmission?.snapshot().revision, !Task.isCancelled, withinBudget {
                switch outcome {
                case .reconciled(_, let slots): refreshStatus = .reconciled(slots)
                case .manifestFailed(let failure, _): refreshStatus = .manifestFailed(failure)
                case .disabled, .cancelled, .superseded: break
                }
            }
            if Task.isCancelled {
                // The BG caller can return now. The writer may still be winding down, so retain
                // the presentation baseline and queue any replacement behind the actual drain.
                isDrainingRefresh = true
                task = Task {
                    await sync.waitForWorkloadToFinish()
                    finishRefresh()
                }
                assessmentDidChange()
                publishActivity()
            } else {
                finishRefresh()
            }
        }
        task = refresh
        publishActivity()
        return refresh
    }

    private func preparePresentationBaseline(admitted: UUID, preferenceRevision: UInt64?) async {
        guard !hasPresentationBaseline(admitted: admitted, preferenceRevision: preferenceRevision) else { return }
        let location = await currentLocation()
        let cached: WSSIAcceptedAssessment?
        if let location, !Task.isCancelled {
            // Retain the point evidence only. Today and Detail still apply source and location expiry.
            let reader = WSSIAcceptedStore(modelContainer: container)
            let status = refreshStatus
            let generation = assessmentGeneration
            if let periods = try? await reader.assess(location.point, at: location.observedAt) {
                cached = .init(location: location, periods: periods, refreshStatus: status,
                               preferenceRevision: preferenceRevision, generation: generation)
            } else {
                cached = nil
            }
        } else {
            cached = nil
        }
        guard admitted == admission, preferenceRevision == preferenceAdmission?.snapshot().revision,
              !Task.isCancelled, !hasPresentationBaseline(admitted: admitted, preferenceRevision: preferenceRevision) else { return }
        presentationBaseline = .init(
            admission: admitted, preferenceRevision: preferenceRevision, location: location, assessment: cached
        )
    }

    private func hasPresentationBaseline(admitted: UUID, preferenceRevision: UInt64?) -> Bool {
        presentationBaseline?.admission == admitted && presentationBaseline?.preferenceRevision == preferenceRevision
    }

    private func finishRefresh() {
        task = nil
        refreshActivity = nil
        isBackgroundRefresh = false
        isDrainingRefresh = false
        if offeredWhileCancelling {
            offeredWhileCancelling = false
            offerRefresh()
        }
        if task == nil { presentationBaseline = nil }
        // Settlement, including cancellation without replacement, invalidates presentation reads.
        assessmentDidChange()
        publishActivity()
    }

    private func beginWorkload(_ id: UUID, admitted: UUID, preferenceRevision: UInt64?) async -> Bool {
        guard !Task.isCancelled, task?.isCancelled == false, preferenceIsCurrent else { return false }
        // Keep preparation inside the workload so the cancelled BG waiter can return before it drains.
        await preparePresentationBaseline(admitted: admitted, preferenceRevision: preferenceRevision)
        guard !Task.isCancelled, task?.isCancelled == false, enabled, admitted == admission, refreshActivity?.id == id,
              preferenceIsCurrent, preferenceRevision == preferenceAdmission?.snapshot().revision else { return false }
        // Fence reads that started before the baseline was available and the first write was allowed.
        assessmentDidChange()
        refreshActivity?.hasStarted = true
        publishActivity()
        return true
    }

    /// A queued replacement becomes active only after the previous workload drains.
    private var isRefreshActive: Bool {
        guard let refreshActivity, refreshActivity.hasStarted, task?.isCancelled == false,
              !isDrainingRefresh, enabled else { return false }
        guard let preference = preferenceAdmission?.snapshot() else { return true }
        return preference.enabled && preference.revision == appliedPreferenceRevision
            && preference.revision == refreshActivity.preferenceRevision
    }

    func refreshActivityUpdates() -> AsyncStream<Bool> {
        publishActivity()
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        activityObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeActivityObserver(id) }
        }
        continuation.yield(publishedActivity)
        return stream
    }

    private func removeActivityObserver(_ id: UUID) {
        activityObservers[id] = nil
    }

    private func publishActivity() {
        let active = isRefreshActive
        guard active != publishedActivity else { return }
        publishedActivity = active
        for observer in activityObservers.values { observer.yield(active) }
    }

    private func assessmentDidChange() {
        assessmentGeneration &+= 1
        invalidateAssessments()
    }

    func assessmentUpdates() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        assessmentObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeAssessmentObserver(id) }
        }
        continuation.yield(())
        return stream
    }

    private func removeAssessmentObserver(_ id: UUID) {
        assessmentObservers[id] = nil
    }

    private func invalidateAssessments() {
        for observer in assessmentObservers.values { observer.yield(()) }
    }

    private var preferenceIsCurrent: Bool {
        guard let state = preferenceAdmission?.snapshot() else { return true }
        return state.enabled && state.revision == appliedPreferenceRevision
    }

    nonisolated func allowsPresentation(of assessment: WSSIAcceptedAssessment) -> Bool {
        guard let preference = preferenceAdmission?.snapshot() else { return true }
        return preference.enabled && preference.revision == assessment.preferenceRevision
    }

    #if DEBUG
    func waitForRefresh() async {
        while let task { await task.value }
    }
    #endif

    func assessment(at time: Date) async throws -> WSSIAcceptedAssessment? {
        try await assessment(at: time, for: .evidence)
    }

    /// A nil result leaves the shared Today/Detail presentation in place until a new invalidation.
    func presentationAssessment(
        at time: Date, replacing presented: WSSIAcceptedAssessment?
    ) async throws -> WSSIAcceptedAssessment? {
        try await assessment(at: time, for: .presentation(replacing: presented))
    }

    private func assessment(at time: Date, for purpose: AssessmentPurpose) async throws -> WSSIAcceptedAssessment? {
        let preferenceSnapshot = preferenceAdmission?.snapshot()
        guard enabled, preferenceSnapshot.map({ $0.enabled && $0.revision == appliedPreferenceRevision }) ?? true else { return nil }
        let admitted = admission
        let preferenceRevision = preferenceSnapshot?.revision
        guard let location = await currentLocation(), admitted == admission,
              preferenceRevision == preferenceAdmission?.snapshot().revision else { return nil }
        if case .presentation(let presented) = purpose, let baseline = presentationBaseline {
            try Task.checkCancellation()
            let hasCurrentPresentation = presented.map { $0.location == location && allowsPresentation(of: $0) } ?? false
            if baseline.location == location {
                guard baseline.admission == admitted, baseline.preferenceRevision == preferenceRevision,
                      let cached = baseline.assessment else { return nil }
                // An immediately following refresh may start before Today reads the previous settlement.
                if hasCurrentPresentation, presented?.generation == cached.generation { return nil }
                return cached
            }
            // A new exact observation resolves independently, even during national reconciliation.
            if hasCurrentPresentation { return nil }
        }
        let status = refreshStatus
        let generation = assessmentGeneration
        // Use a fresh context against the committed store. A suspended writer may hold uncommitted models.
        let reader = WSSIAcceptedStore(modelContainer: container)
        let result: Result<[WSSIAcceptedAssessment.Period], any Error>
        do {
            result = .success(try await reader.assess(location.point, at: time))
        } catch {
            result = .failure(error)
        }
        // An obsolete read error must not settle the replacement point's presentation either.
        let latest = await currentLocation()
        guard admitted == admission, preferenceRevision == preferenceAdmission?.snapshot().revision, latest == location, generation == assessmentGeneration else { return nil }
        try Task.checkCancellation()
        let periods = try result.get()
        let update = WSSIAcceptedAssessment(location: location, periods: periods, refreshStatus: status,
                                            preferenceRevision: preferenceRevision, generation: generation)
        if case .presentation = purpose, task != nil {
            if let baseline = presentationBaseline, baseline.location == location,
               baseline.admission == admitted, baseline.preferenceRevision == preferenceRevision {
                return baseline.assessment
            }
            // Keep the new observation's independently resolved meaning for late subscribers, too.
            presentationBaseline = .init(
                admission: admitted, preferenceRevision: preferenceRevision, location: location, assessment: update
            )
        }
        return update
    }

    func geometry(
        product: WSSIProduct, day: Int, revision: UUID, at time: Date
    ) async throws -> WSSIAcceptedGeometry? {
        let preferenceSnapshot = preferenceAdmission?.snapshot()
        guard enabled, preferenceSnapshot.map({ $0.enabled && $0.revision == appliedPreferenceRevision }) ?? true else { return nil }
        let admitted = admission
        let preferenceRevision = preferenceSnapshot?.revision
        let reader = WSSIAcceptedStore(modelContainer: container)
        let result = try await reader.geometry(product: product, day: day, revision: revision, at: time)
        guard admitted == admission, preferenceRevision == preferenceAdmission?.snapshot().revision else { return nil }
        try Task.checkCancellation()
        return result
    }
}

private extension WSSIAcceptedStore {
    func assess(_ point: Coordinate2D, at time: Date) throws -> [WSSIAcceptedAssessment.Period] {
        assert(!Thread.isMainThread)
        let advertised = try manifest()?.document.datasets ?? []
        let inSupportedDomain = WSSIPointAssessment.isInSupportedDomain(point)
        return try WSSIProduct.allCases.flatMap { product in
            try (1...3).map { day in
                try Task.checkCancellation()
                let accepted = try slot(product: product, day: day)
                let status = advertised.first { $0.product == product && $0.day == day }
                let entry = WSSIManifestEntry(
                    product: product, day: day, validity: accepted?.validity(at: time) ?? .neverAccepted,
                    sourceStatus: status?.sourceStatus ?? .unknown, pollHealth: status?.pollHealth ?? .unknown,
                    coverage: accepted?.coverage ?? .unknown, accepted: accepted?.revision
                )
                let assessment = try WSSIPointAssessment.evaluate(
                    entry: entry, point: point, at: time, inSupportedDomain: inSupportedDomain
                ) {
                    accepted?.geometry
                }
                return .init(assessment: assessment, coverage: entry.coverage)
            }
        }
    }

    func geometry(
        product: WSSIProduct, day: Int, revision: UUID, at time: Date
    ) throws -> WSSIAcceptedGeometry? {
        assert(!Thread.isMainThread)
        try Task.checkCancellation()
        guard let slot = try slot(product: product, day: day), slot.revision.revision == revision,
              slot.validity(at: time) != .expired else { return nil }
        let entry = WSSIManifestEntry(
            product: product, day: day, validity: slot.validity(at: time),
            sourceStatus: .unknown, pollHealth: .unknown, coverage: slot.coverage, accepted: slot.revision
        )
        return .init(geometry: try WSSISourceDecoder.geometry(from: slot.geometry, for: entry),
                     revision: slot.revision, validity: entry.validity)
    }
}
