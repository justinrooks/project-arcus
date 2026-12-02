//
//  Dependencies.swift
//  SkyAware
//
//  Created by Justin Rooks on 12/24/25.
//

import Foundation
import OSLog
import SwiftData
import UIKit

final class Dependencies: Sendable {
    static let liveAppRefreshID = "com.skyaware.app.refresh"
    // MARK: Core config

    let appRefreshID: String
    let logger: Logger
    let wssi: WSSIForeground?
    let winterImpactsPreference: WinterImpactsPreferenceController?
    let persistenceMode: SkyAwarePersistentStoreBootstrap.Mode
    let allowsBackgroundPersistence: @Sendable () async -> Bool
    
    // MARK: Data / persistence
    
    private let _modelContainer: ModelContainer?
    
    private let _outlookRepo: ConvectiveOutlookRepo?
    private let _mesoRepo: MesoRepo?
    private let _alertRepo: AlertRepo?
    private let _stormRiskRepo: StormRiskRepo?
    private let _severeRiskRepo: SevereRiskRepo?
    private let _healthStore: BgHealthStore?
    private let _homeProjectionStore: HomeProjectionStore?
    private let _feedStateStore: FeedStateStore?
    private let _homeIngestionCoordinator: (any HomeIngestionCoordinating)?
    
    // MARK: Location / grid
    
    private let _locationProvider: LocationProvider?
    private let _locationManager: LocationManager?
    private let _gridProvider: GridPointProvider?
    private let _locationSession: LocationSession?
    private let _locationContextResolver: (any LocationContextResolving)?
    
    // MARK: Weatherkit
    private let _weatherClient: WeatherClient?
    
    // MARK: Providers
    
    private let _spcProvider: SpcProvider?
    private let _nwsProvider: NwsProvider?
    private let _arcusProvider: ArcusAlertProvider?
    private let _arcusMesoProvider: (any ArcusMesoQuerying & RemoteMesoResolving)?
    
    // MARK: Background orchestration
    
    private let _refreshPolicy: RefreshPolicy?
    private let _cadencePolicy: CadencePolicy?
    private let _orchestrator: BackgroundOrchestrator?
    private let _scheduler: BackgroundScheduler?
    
    // MARK: Public non-optional accessors
    var modelContainer: ModelContainer {
        guard let value = _modelContainer else {
            fatalError("Dependencies.modelContainer used while unconfigured")
        }
        return value
    }
    var outlookRepo: ConvectiveOutlookRepo {
        guard let value = _outlookRepo else {
            fatalError("Dependencies.outlookRepo used while unconfigured")
        }
        return value
    }
    var mesoRepo: MesoRepo {
        guard let value = _mesoRepo else {
            fatalError("Dependencies.mesoRepo used while unconfigured")
        }
        return value
    }
    var alertRepo: AlertRepo {
        guard let value = _alertRepo else {
            fatalError("Dependencies.alertRepo used while unconfigured")
        }
        return value
    }
    var stormRiskRepo: StormRiskRepo {
        guard let value = _stormRiskRepo else {
            fatalError("Dependencies.stormRiskRepo used while unconfigured")
        }
        return value
    }
    var severeRiskRepo: SevereRiskRepo {
        guard let value = _severeRiskRepo else {
            fatalError("Dependencies.severeRiskRepo used while unconfigured")
        }
        return value
    }
    var healthStore: BgHealthStore {
        guard let value = _healthStore else {
            fatalError("Dependencies.healthStore used while unconfigured")
        }
        return value
    }
    var homeProjectionStore: HomeProjectionStore {
        guard let value = _homeProjectionStore else {
            fatalError("Dependencies.homeProjectionStore used while unconfigured")
        }
        return value
    }
    var feedStateStore: FeedStateStore {
        guard let value = _feedStateStore else {
            fatalError("Dependencies.feedStateStore used while unconfigured")
        }
        return value
    }
    var alertDetailReconciliationObservation: (feedStateStore: FeedStateStore, alertRepo: AlertRepo)? {
        guard let feedStateStore = _feedStateStore, let alertRepo = _alertRepo else {
            return nil
        }
        return (feedStateStore, alertRepo)
    }
    var homeIngestionCoordinator: any HomeIngestionCoordinating {
        guard let value = _homeIngestionCoordinator else {
            fatalError("Dependencies.homeIngestionCoordinator used while unconfigured")
        }
        return value
    }
    var locationProvider: LocationProvider {
        guard let value = _locationProvider else {
            fatalError("Dependencies.locationProvider used while unconfigured")
        }
        return value
    }
    var locationManager: LocationManager {
        guard let value = _locationManager else {
            fatalError("Dependencies.locationManager used while unconfigured")
        }
        return value
    }
    
    var weatherClient: WeatherClient {
        guard let value = _weatherClient else {
            fatalError("Dependencies.weatherClient used while unconfigured")
        }
        return value
    }
    
    var gridProvider: GridPointProvider {
        guard let value = _gridProvider else {
            fatalError("Dependencies.gridProvider used while unconfigured")
        }
        return value
    }
    @MainActor
    var locationSession: LocationSession {
        guard let value = _locationSession else {
            fatalError("Dependencies.locationSession used while unconfigured")
        }
        return value
    }
    var locationContextResolver: any LocationContextResolving {
        guard let value = _locationContextResolver else {
            fatalError("Dependencies.locationContextResolver used while unconfigured")
        }
        return value
    }
    var spcProvider: SpcProvider {
        guard let value = _spcProvider else {
            fatalError("Dependencies.spcProvider used while unconfigured")
        }
        return value
    }
    var nwsProvider: NwsProvider {
        guard let value = _nwsProvider else {
            fatalError("Dependencies.nwsProvider used while unconfigured")
        }
        return value
    }
    
    var arcusProvider: ArcusAlertProvider {
        guard let value = _arcusProvider else {
            fatalError("Dependencies.arcusProvider used while unconfigured")
        }
        return value
    }

    var arcusMesoProvider: any ArcusMesoQuerying & RemoteMesoResolving {
        guard let value = _arcusMesoProvider else {
            fatalError("Dependencies.arcusMesoProvider used while unconfigured")
        }
        return value
    }
    
    var refreshPolicy: RefreshPolicy {
        guard let value = _refreshPolicy else {
            fatalError("Dependencies.refreshPolicy used while unconfigured")
        }
        return value
    }
    var cadencePolicy: CadencePolicy {
        guard let value = _cadencePolicy else {
            fatalError("Dependencies.cadencePolicy used while unconfigured")
        }
        return value
    }
    var orchestrator: BackgroundOrchestrator {
        guard let value = _orchestrator else {
            fatalError("Dependencies.orchestrator used while unconfigured")
        }
        return value
    }
    var scheduler: BackgroundScheduler {
        guard let value = _scheduler else {
            fatalError("Dependencies.scheduler used while unconfigured")
        }
        return value
    }
    
    // MARK: Protocol surfaces - SPC
    var spcSync: any SpcSyncing {
        guard let _spcProvider else {
            fatalError("Dependencies.spcSync used while unconfigured")
        }
        return _spcProvider
    }
    
    var spcRisk: any SpcRiskQuerying {
        guard let _spcProvider else {
            fatalError("Dependencies.spcRisk used while unconfigured")
        }
        return _spcProvider
    }
    
    var spcMapData: any SpcMapData {
        guard let _spcProvider else {
            fatalError("Dependencies.spcMapData used while unconfigured")
        }
        return _spcProvider
    }
    
    var spcOutlook: any SpcOutlookQuerying {
        guard let _spcProvider else {
            fatalError("Dependencies.spcOulook used while unconfigured")
        }
        return _spcProvider
    }
    
    // MARK: Protocol surfaces - NWS
    var nwsMetadata: any NwsMetadataProviding {
        guard let _nwsProvider else {
            fatalError("Dependencies.nwsMetadata used while unconfigured")
        }
        return _nwsProvider
    }
    
    // MARK: Protocol surfaces - Location
    var locationClient: LocationClient {
        guard let _locationProvider else {
            fatalError("Dependencies.locationClient used while unconfigured")
        }
        return makeLocationClient(provider: _locationProvider)
    }
    
    
    // MARK: - Designated initializer
    init(
        appRefreshID: String,
        logger: Logger,
        persistenceMode: SkyAwarePersistentStoreBootstrap.Mode,
        allowsBackgroundPersistence: @escaping @Sendable () async -> Bool,
        modelContainer: ModelContainer?,
        outlookRepo: ConvectiveOutlookRepo?,
        mesoRepo: MesoRepo?,
        alertRepo: AlertRepo?,
        stormRiskRepo: StormRiskRepo?,
        severeRiskRepo: SevereRiskRepo?,
        healthStore: BgHealthStore?,
        homeProjectionStore: HomeProjectionStore?,
        feedStateStore: FeedStateStore?,
        homeIngestionCoordinator: (any HomeIngestionCoordinating)?,
        locationProvider: LocationProvider?,
        locationManager: LocationManager?,
        gridProvider: GridPointProvider?,
        locationSession: LocationSession?,
        locationContextResolver: (any LocationContextResolving)?,
        spcProvider: SpcProvider?,
        nwsProvider: NwsProvider?,
        arcusProvider: ArcusAlertProvider?,
        arcusMesoProvider: (any ArcusMesoQuerying & RemoteMesoResolving)?,
        refreshPolicy: RefreshPolicy?,
        cadencePolicy: CadencePolicy?,
        orchestrator: BackgroundOrchestrator?,
        scheduler: BackgroundScheduler?,
        weatherClient: WeatherClient?,
        wssi: WSSIForeground? = nil,
        winterImpactsPreference: WinterImpactsPreferenceController? = nil
    ) {
        self.appRefreshID = appRefreshID
        self.logger = logger
        self.wssi = wssi
        self.winterImpactsPreference = winterImpactsPreference
        self.persistenceMode = persistenceMode
        self.allowsBackgroundPersistence = allowsBackgroundPersistence
        self._modelContainer = modelContainer
        self._outlookRepo = outlookRepo
        self._mesoRepo = mesoRepo
        self._alertRepo = alertRepo
        self._stormRiskRepo = stormRiskRepo
        self._severeRiskRepo = severeRiskRepo
        self._healthStore = healthStore
        self._homeProjectionStore = homeProjectionStore
        self._feedStateStore = feedStateStore
        self._homeIngestionCoordinator = homeIngestionCoordinator
        self._locationProvider = locationProvider
        self._locationManager = locationManager
        self._gridProvider = gridProvider
        self._locationSession = locationSession
        self._locationContextResolver = locationContextResolver
        self._spcProvider = spcProvider
        self._nwsProvider = nwsProvider
        self._arcusProvider = arcusProvider
        self._arcusMesoProvider = arcusMesoProvider
        self._refreshPolicy = refreshPolicy
        self._cadencePolicy = cadencePolicy
        self._orchestrator = orchestrator
        self._scheduler = scheduler
        self._weatherClient = weatherClient
    }
    
    @MainActor
    static func live(
        arcusReachabilityTracker: any ArcusSignalReachabilityReporting = NoOpArcusSignalReachabilityReporter()
    ) throws -> Dependencies {
        let locationRuntime = LocationPresenceRuntime.shared
        let logger = Logger.appDependencies
        let appRefreshID = liveAppRefreshID
        let isUITestStaticHome = ProcessInfo.processInfo.environment["UI_TESTS_STATIC_HOME"] == "1"
        
        // Shared SwiftData context
        let schema = Schema(versionedSchema: SkyAwarePersistenceSchema.self)
        let config = isUITestStaticHome
            ? ModelConfiguration(isStoredInMemoryOnly: true)
            : ModelConfiguration(
                SkyAwarePersistentStoreBootstrap.storeName,
                schema: schema,
                url: SkyAwarePersistentStoreBootstrap.storeURL()
            )
        let container: ModelContainer
        let persistenceMode: SkyAwarePersistentStoreBootstrap.Mode
        do {
            if isUITestStaticHome {
                container = try ModelContainer(for: schema, configurations: config)
                persistenceMode = .transient
            } else {
                let result = try SkyAwarePersistentStoreBootstrap.open(
                    schema: schema,
                    configuration: config,
                    migrationPlan: SkyAwarePersistenceMigrationPlan.self,
                    isProtectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
                )
                container = result.container
                persistenceMode = result.mode
            }
            Logger.appMain.notice(
                "ModelContainer created mode=\(String(describing: persistenceMode), privacy: .public)"
            )
        } catch {
            // No providers, location subscriptions, or background handlers exist yet.
            // The app-owned startup coordinator can safely retry this construction.
            throw error
        }
        let allowsBackgroundPersistence: @Sendable () async -> Bool = {
            // A successfully opened store remains accessible after first unlock even when
            // the device locks again. isProtectedDataAvailable describes stricter protection.
            persistenceMode == .persistent
        }
        
        // Configure the network cache
        URLCache.shared = .skyAwareCache
        logger.debug("URLCache configured for SkyAware")
        
        // HTTP clients
        let responseObserver = LastGlobalSuccessHTTPObserver()
        let httpClient = URLSessionHTTPClient(observer: responseObserver)
        let nwsClient = NwsHttpClient(http: httpClient)
        let spcClient = SpcHttpClient(http: httpClient)
        let arcusBaseURL = ArcusSignalConfiguration.baseURL()
        let arcusClient = ArcusHttpClient(
            baseURL: arcusBaseURL,
            http: httpClient,
            reachabilityReporter: arcusReachabilityTracker
        )
        let stormSetupClient = StormSetupHTTPClient(
            baseURL: arcusBaseURL,
            http: URLSessionHTTPClient(observer: responseObserver, foregroundPolicy: StormSetupHTTPClient.foregroundPolicy)
        )
        let airQualityClient = AirQualityHTTPClient(baseURL: arcusBaseURL, http: httpClient)
        let metadataRepo = locationRuntime.metadataRepo

        // The same location authority survives weather-store startup failure and relaunch.
        let locationUploadCoordinator = locationRuntime.pusher
        let locationProvider = locationRuntime.provider
        let locationManager = locationRuntime.manager

        // Create our data layer repos
        let outlookRepo    = ConvectiveOutlookRepo(modelContainer: container)
        let mesoRepo       = MesoRepo(modelContainer: container)
        let alertRepo      = AlertRepo(modelContainer: container)
        let stormRiskRepo  = StormRiskRepo(modelContainer: container)
        let severeRiskRepo = SevereRiskRepo(modelContainer: container)
        let fireRiskRepo   = FireRiskRepo(modelContainer: container)
        let spcMapBatchPersistenceRepo = SpcMapBatchPersistenceRepo(modelContainer: container)
        let healthStore    = BgHealthStore(modelContainer: container)
        let homeProjectionStore = HomeProjectionStore(modelContainer: container)
        Task {
            await homeProjectionStore.configureAwarenessSnapshots(.live)
        }
        let feedStateStore = FeedStateStore()
        
        logger.debug("Repositories initialized")
        
        let widgetSnapshotRefresher: (any WidgetSnapshotRefreshing)?
        if let widgetSnapshotStore = try? WidgetSnapshotStore() {
            widgetSnapshotRefresher = WidgetSnapshotRefreshCoordinator(store: widgetSnapshotStore)
        } else {
            logger.error("Widget snapshot store unavailable; widget refresh writes are disabled")
            widgetSnapshotRefresher = nil
        }

        // Providers
        let spc = SpcProvider(outlookRepo: outlookRepo,
                              mesoRepo: mesoRepo,
                              alertRepo: alertRepo,
                              stormRiskRepo: stormRiskRepo,
                              severeRiskRepo: severeRiskRepo,
                              fireRiskRepo: fireRiskRepo,
                              spcMapBatchPersistenceRepo: spcMapBatchPersistenceRepo,
                              client: spcClient,
                              feedStateStore: feedStateStore,
                              onFireRevisionReplaced: {
                                  let refresher = shouldRefreshHomeWidgetsForEnvironment(ProcessInfo.processInfo.environment)
                                      ? widgetSnapshotRefresher : nil
                                  await homeProjectionStore.publishFireSourceReplacement(widgetRefresher: refresher)
                              })
        let spcProvider = spc
        logger.debug("SPC provider initialized")

        let gridProvider = locationRuntime.gridProvider
        logger.info("GridPoint provider initialized")

        let locationContextResolver = LocationContextResolver(
            locationClient: makeLocationClient(provider: locationProvider),
            locationProvider: locationProvider,
            gridPointProvider: gridProvider,
            authorizationStatusProvider: {
                await MainActor.run { locationManager.authStatus }
            },
            authorizationRequester: { isActive in
                await MainActor.run {
                    locationManager.checkLocationAuthorization(isActive: isActive)
                }
            },
            refreshCurrentLocation: { timeout in
                await locationManager.refreshCurrentLocation(timeout: timeout)
            }
        )
        logger.info("Location context resolver initialized")

        let locationSession = LocationSession(
            locationClient: makeLocationClient(provider: locationProvider),
            locationManager: locationManager,
            locationContextResolver: locationContextResolver,
            locationUploadCoordinator: locationUploadCoordinator,
            durableContextCache: DurableLocationContextCache(),
            retentionCoordinator: HomeProjectionRetentionCoordinator.forStore(container),
            onContextPublished: { await homeProjectionStore.publishAcceptedAwareness() },
            onDisplayEnriched: { context in
                do { try await homeProjectionStore.updateDisplayMetadata(for: context) }
                catch { Logger.appHomeRefresh.error("Unable to retain location display metadata") }
            }
        )
        logger.info("Location session initialized")
        Task { @MainActor in
            RemoteNotificationRegistrar.shared.setTokenStoredObserver { _ in
                await locationSession.drainPendingLocationUploads()
            }
        }
        
        let nws = NwsProvider(
            alertRepo: alertRepo,
            metadataRepo: metadataRepo,
            gridMetadataProvider: gridProvider,
            client: nwsClient)
        let nwsProvider = nws
        logger.debug("NWS provider initialized")
        
        let arcus = ArcusAlertProvider(
            alertRepo: alertRepo,
            client: arcusClient,
            feedStateStore: feedStateStore)
        let arcusProvider = arcus
        logger.debug("Arcus provider initialized")
        
        // Background policies
        let refreshPolicy = RefreshPolicy()
        let cadencePolicy = CadencePolicy()
        logger.info("Refresh policy & cadence configured")

        let notificationSettingsProvider = UserDefaultsNotificationSettingsProvider()

        logger.debug("Composing morning summary engine")
        let morning = MorningEngine(
            rule: AmRangeLocalRule(),
            gate: MorningGate(store: DefaultMorningStore()),
            composer: MorningComposer(),
            sender: Sender()
        )
        
        logger.debug("Composing meso notification engine")
        let meso = MesoEngine(
            rule: MesoRule(),
            gate: MesoGate(store: DefaultMesoStore()),
            composer: MesoComposer(),
            sender: Sender(),
            spc: spc
        )

        logger.debug("Composing watch notification engine")
        let watchEngine = WatchEngine(
            rule: WatchRule(),
            gate: WatchGate(store: DefaultWatchStore()),
            composer: WatchComposer(),
            sender: Sender()
        )

        logger.debug("Composing risk change notification engine")
        let riskChangeEngine = RiskChangeEngine(
            rule: RiskChangeRule(),
            gate: RiskChangeGate(store: DefaultRiskChangeStore()),
            composer: RiskChangeComposer(),
            sender: Sender()
        )

        let weatherClient = WeatherClient()
        logger.debug("WeatherKit client initialized")

        let stormSetupPreferencesReader: @Sendable () async -> StormSetupPreferences = {
            await MainActor.run {
                StormSetupPreferences(
                    stormSetupEnabled: UserDefaults.shared?.object(forKey: "stormSetupEnabled") as? Bool ?? false,
                    detailedIngredientsEnabled: UserDefaults.shared?.object(forKey: "detailedIngredientsEnabled") as? Bool ?? false
                )
            }
        }

        let arcusMesoProvider = ArcusMesoProvider(client: ArcusMesoHTTPClient(
            baseURL: arcusBaseURL,
            http: httpClient,
            reachabilityReporter: arcusReachabilityTracker
        ), repo: mesoRepo, homeProjections: homeProjectionStore)
        let homeSnapshotStore = HomeSnapshotStore(
            spcRisk: spc,
            spcOutlook: spc,
            arcusAlerts: arcus,
            arcusMesos: arcusMesoProvider
        )
        let winterImpacts = WinterImpactsRuntime(
            defaults: UserDefaults.shared ?? .standard,
            origin: isUITestStaticHome ? nil : ArcusForgeConfiguration.configuredBaseURL(),
            container: container,
            currentLocation: {
                await locationSession.acceptedPointObservation().flatMap(WSSIAcceptedAssessment.Location.init)
            }
        )
        let wssi = winterImpacts.service
        let homeIngestionExecutor = HomeIngestionExecutor(
            environment: .init(
                logger: Logger.appHomeRefresh,
                spcSync: spc,
                arcusAlertSync: arcus,
                weatherClient: weatherClient,
                locationSession: locationSession,
                snapshotStore: homeSnapshotStore,
                projectionStore: homeProjectionStore,
                feedStateStore: feedStateStore,
                widgetSnapshotRefresher: widgetSnapshotRefresher,
                stormSetupQuerying: stormSetupClient,
                airQualityQuerying: airQualityClient,
                stormSetupPreferencesReader: stormSetupPreferencesReader,
                wssi: wssi,
                fireRiskRepo: fireRiskRepo
            )
        )
        let homeIngestionCoordinator = HomeIngestionCoordinator(executor: homeIngestionExecutor)

        let backgroundLocationChangeHandler = BackgroundLocationChangeHandler(
            coordinator: homeIngestionCoordinator,
            watchEngine: watchEngine,
            riskChangeEngine: riskChangeEngine,
            notificationSettingsProvider: notificationSettingsProvider,
            allowsBackgroundIngestion: allowsBackgroundPersistence,
            acceptedFireObservation: { await locationSession.acceptedPointObservation() }
        )

        locationManager.setBackgroundLocationChangeHandler {
            await backgroundLocationChangeHandler.handleLocationChange()
        }
        
        let orchestrator = BackgroundOrchestrator(
            coordinator: homeIngestionCoordinator,
            policy: refreshPolicy,
            engine: morning,
            mesoEngine: meso,
            riskChangeEngine: riskChangeEngine,
            health: healthStore,
            cadence: cadencePolicy,
            notificationSettingsProvider: notificationSettingsProvider,
            pendingUploadDrainer: locationUploadCoordinator,
            morningFireAssessment: { observation in
                guard let current = await locationSession.fireObservation(
                    fallback: observation, allowsScheduledReuse: true, requiresAlwaysAuthorization: false
                ), current.hasSameObservation(as: observation) else { return nil }
                let authority = await locationSession.fireObservationAuthority
                return try? await homeProjectionStore.currentFireProjection(
                    for: observation, observationAuthority: authority
                )
            },
            winterAssessmentSource: wssi.map { service in
                .init(
                    load: { time, publish in publish(try? await service.assessment(at: time)) },
                    currentLocation: {
                        await locationSession.acceptedPointObservation().flatMap(WSSIAcceptedAssessment.Location.init)
                    }
                )
            }
        )
        
        let scheduler = BackgroundScheduler(refreshId: appRefreshID)
        logger.info("Dependencies configured; background orchestrator ready")
        
        return Dependencies(
            appRefreshID: appRefreshID,
            logger: logger,
            persistenceMode: persistenceMode,
            allowsBackgroundPersistence: allowsBackgroundPersistence,
            modelContainer: container,
            outlookRepo: outlookRepo,
            mesoRepo: mesoRepo,
            alertRepo: alertRepo,
            stormRiskRepo: stormRiskRepo,
            severeRiskRepo: severeRiskRepo,
            healthStore: healthStore,
            homeProjectionStore: homeProjectionStore,
            feedStateStore: feedStateStore,
            homeIngestionCoordinator: homeIngestionCoordinator,
            locationProvider: locationProvider,
            locationManager: locationManager,
            gridProvider: gridProvider,
            locationSession: locationSession,
            locationContextResolver: locationContextResolver,
            spcProvider: spcProvider,
            nwsProvider: nwsProvider,
            arcusProvider: arcusProvider,
            arcusMesoProvider: arcusMesoProvider,
            refreshPolicy: refreshPolicy,
            cadencePolicy: cadencePolicy,
            orchestrator: orchestrator,
            scheduler: scheduler,
            weatherClient: weatherClient,
            wssi: wssi,
            winterImpactsPreference: winterImpacts.preference
        )
    }
    
    static var unconfigured: Dependencies { Dependencies(appRefreshID: "UNCONFIGURED",
                                                         logger: Logger(subsystem: "SkyAware", category: "UnconfiguredDeps"),
                                                         persistenceMode: .transient,
                                                         allowsBackgroundPersistence: { false },
                                                         modelContainer: nil,
                                                         outlookRepo: nil,
                                                         mesoRepo: nil,
                                                         alertRepo: nil,
                                                         stormRiskRepo: nil,
                                                         severeRiskRepo: nil,
                                                         healthStore: nil,
                                                         homeProjectionStore: nil,
                                                         feedStateStore: nil,
                                                         homeIngestionCoordinator: nil,
                                                         locationProvider: nil,
                                                         locationManager: nil,
                                                         gridProvider: nil,
                                                         locationSession: nil,
                                                         locationContextResolver: nil,
                                                         spcProvider: nil,
                                                         nwsProvider: nil,
                                                         arcusProvider: nil,
                                                         arcusMesoProvider: nil,
                                                         refreshPolicy: nil,
                                                         cadencePolicy: nil,
                                                         orchestrator: nil,
                                                         scheduler: nil,
                                                         weatherClient: nil)
    }

    struct UserDefaultsNotificationSettingsProvider: NotificationSettingsProviding {
        private let suiteName: String?

        init(suiteName: String? = nil) {
            self.suiteName = suiteName
        }

        func current() async -> NotificationSettings {
            await MainActor.run {
                NotificationSettings(
                    morningSummariesEnabled: readBoolSetting(forKey: "morningSummaryEnabled", defaultValue: true),
                    mesoNotificationsEnabled: readBoolSetting(forKey: "mesoNotificationEnabled", defaultValue: true),
                    riskChangeNotificationsEnabled: readBoolSetting(
                        forKey: "riskChangeNotificationEnabled",
                        defaultValue: true
                    ),
                    serverOwnsMesoNotificationDelivery: readBoolSetting(
                        forKey: HTTPDevicePreferenceSyncUploader.ownershipDefaultsKey,
                        defaultValue: false
                    ),
                    winterImpactsEnabled: readBoolSetting(
                        forKey: WinterImpactsPreference.enabledKey,
                        defaultValue: false
                    )
                )
            }
        }

        @MainActor
        private func readBoolSetting(forKey key: String, defaultValue: Bool) -> Bool {
            let userDefaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? UserDefaults.shared
            if let value = userDefaults?.object(forKey: key) as? Bool {
                return value
            }
            return defaultValue
        }
    }
}
