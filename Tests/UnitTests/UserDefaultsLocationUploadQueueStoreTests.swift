import Foundation
import CoreLocation
import Testing
import ArcusCore
@testable import SkyAware

@Suite("UserDefaultsLocationUploadQueueStore")
struct UserDefaultsLocationUploadQueueStoreTests {
    @Test("imports shipped requests, commits replacements and does not reimport after draining")
    func saveLoadAndClear_roundTripsDurableOperations() async throws {
        let suiteName = "UserDefaultsLocationUploadQueueStoreTests.\(UUID().uuidString)"
        let key = "pending-requests"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let requestedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let capturedAt = Date(timeIntervalSince1970: 1_699_999_900)
        let context = PersistedLocationContext(
            LocationContext(
                snapshot: LocationSnapshot(
                    coordinates: CLLocationCoordinate2D(latitude: 39.7392, longitude: -104.9903),
                    timestamp: capturedAt,
                    accuracy: 12.5,
                    placemarkSummary: "Denver, CO",
                    h3Cell: 0x872681364FFFFFF
                ),
                h3Cell: 0x872681364FFFFFF,
                grid: GridPointSnapshot(
                    nwsId: "KBOU",
                    latitude: 39.7392,
                    longitude: -104.9903,
                    gridId: "BOU",
                    gridX: 50,
                    gridY: 99,
                    forecastURL: nil,
                    forecastHourlyURL: nil,
                    forecastGridDataURL: nil,
                    observationStationsURL: nil,
                    city: "Denver",
                    state: "CO",
                    timeZoneId: "America/Denver",
                    radarStationId: "KFTG",
                    forecastZone: "COZ040",
                    countyCode: "08031",
                    fireZone: "COZ040",
                    countyLabel: "Denver",
                    fireZoneLabel: "Northeast Colorado"
                )
            )
        )
        let requests = [
            PersistedLocationUploadRequest(
                source: .manualRefresh,
                reason: .locationResolved,
                forceUpload: false,
                installationId: "install-location",
                requestedAt: requestedAt,
                isSubscribed: true,
                authorizationState: "authorizedAlways",
                apnsToken: "token-location",
                operation: .locationSnapshot(context: context)
            ),
            PersistedLocationUploadRequest(
                source: .settingsPreference,
                reason: .preferenceChanged,
                forceUpload: true,
                installationId: "install-preference",
                requestedAt: requestedAt.addingTimeInterval(60),
                isSubscribed: false,
                authorizationState: "authorizedWhenInUse",
                apnsToken: "token-preference",
                operation: .preferenceSync
            )
        ]

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacy = try encoder.encode(requests)
        defaults.set(legacy, forKey: key)
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "pending.json")
        func reopen() -> FileLocationUploadQueueStore {
            .init(fileURL: file, legacySuite: suiteName, legacyKey: key)
        }

        #expect(try await reopen().loadPendingRequests() == requests)
        #expect(defaults.data(forKey: key) == nil)
        #expect(try JSONDecoder().decode([PersistedLocationUploadRequest].self, from: Data(contentsOf: file)) == requests)

        try await reopen().savePendingRequests([requests[1]])
        #expect(try await reopen().loadPendingRequests() == [requests[1]])
        try await reopen().savePendingRequests([])
        defaults.set(legacy, forKey: key) // Interrupted legacy retirement must not resurrect old intent.
        #expect(try await reopen().loadPendingRequests().isEmpty)
        #expect(defaults.data(forKey: key) == nil)
    }

    @Test("a corrupt authoritative file never falls back to legacy or clears it")
    func corruptCommittedQueueDoesNotReimport() async throws {
        let suite = "queue-corruption-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let legacy = Data("[]".utf8)
        let corrupt = Data("{".utf8)
        defaults.set(legacy, forKey: "queue")
        try corrupt.write(to: file)
        let store = FileLocationUploadQueueStore(fileURL: file, legacySuite: suite, legacyKey: "queue")
        await #expect(throws: DecodingError.self) { try await store.loadPendingRequests() }
        #expect(try Data(contentsOf: file) == corrupt)
        #expect(defaults.data(forKey: "queue") == legacy)
    }

    @Test("a failed import leaves its source available for a later reopen")
    func interruptedImportKeepsLegacy() async throws {
        let suite = "queue-import-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let parent = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        try Data().write(to: parent) // Parent cannot be created as a directory.
        let legacy = Data("[]".utf8)
        defaults.set(legacy, forKey: "queue")
        let file = parent.appending(path: "pending.json")
        func reopen() -> FileLocationUploadQueueStore {
            .init(fileURL: file, legacySuite: suite, legacyKey: "queue")
        }
        await #expect(throws: (any Error).self) { try await reopen().loadPendingRequests() }
        #expect(defaults.data(forKey: "queue") == legacy)
        try FileManager.default.removeItem(at: parent)
        #expect(try await reopen().loadPendingRequests().isEmpty)
        #expect(try Data(contentsOf: file) == legacy)
        #expect(defaults.data(forKey: "queue") == nil)
    }
}
