//
//  LocationUploadQueueStore.swift
//  SkyAware
//

import Foundation

protocol LocationUploadQueueStoring: Sendable {
    func loadPendingRequests() async throws -> [PersistedLocationUploadRequest]
    func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async throws
}

/// Preserve Date's full reference-time value locally; accept the previous ISO-8601 representation on read.
/// Transport date coding remains owned by the HTTP clients.
enum LocationPersistenceCoding {
    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            if let seconds = try? value.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            return try Date.ISO8601FormatStyle().parse(value.decode(String.self))
        }
        return decoder
    }
}

/// The file, including an empty queue, supersedes the legacy defaults value.
actor FileLocationUploadQueueStore: LocationUploadQueueStoring {
    private let fileURL: URL
    private let legacySuite: String
    private let legacyKey: String

    init(fileURL: URL, legacySuite: String, legacyKey: String) {
        self.fileURL = fileURL
        self.legacySuite = legacySuite
        self.legacyKey = legacyKey
    }

    func loadPendingRequests() throws -> [PersistedLocationUploadRequest] {
        let decoder = LocationPersistenceCoding.makeDecoder()
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let defaults = UserDefaults(suiteName: legacySuite) ?? .standard
            guard let legacy = defaults.object(forKey: legacyKey) else { return [] }
            guard let legacyData = legacy as? Data else { throw CocoaError(.fileReadCorruptFile) }
            let requests = try decoder.decode([PersistedLocationUploadRequest].self, from: legacyData)
            try savePendingRequests(requests)
            defaults.removeObject(forKey: legacyKey)
            return requests
        }
        let requests = try decoder.decode([PersistedLocationUploadRequest].self, from: data)
        // An interrupted import may have committed the file before retiring the old key.
        (UserDefaults(suiteName: legacySuite) ?? .standard).removeObject(forKey: legacyKey)
        return requests
    }

    func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) throws {
        let data = try JSONEncoder().encode(requests)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

actor UserDefaultsLocationUploadQueueStore: LocationUploadQueueStoring {
    private let defaults: UserDefaults
    private let key: String
    private let encoder = JSONEncoder()
    private let decoder = LocationPersistenceCoding.makeDecoder()

    init(suiteName: String, key: String) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
        self.key = key
    }

    func loadPendingRequests() async -> [PersistedLocationUploadRequest] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? decoder.decode([PersistedLocationUploadRequest].self, from: data)) ?? []
    }

    func savePendingRequests(_ requests: [PersistedLocationUploadRequest]) async throws {
        if requests.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        let data = try encoder.encode(requests)
        defaults.set(data, forKey: key)
    }
}
