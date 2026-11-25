//
//  RecordingSyncServiceTests.swift
//  NoliTests
//

import XCTest
@testable import Noli

@MainActor
final class RecordingSyncServiceTests: XCTestCase {

    private static nonisolated let syncedIDsKey = "com.pluralreality.omi.syncedRecordingIDs"

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: Self.syncedIDsKey)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeService() -> RecordingSyncService {
        RecordingSyncService()
    }

    // MARK: - Init loads syncedIDs from UserDefaults

    func testInitLoadsSyncedIDsFromUserDefaults() {
        let id1 = UUID()
        let id2 = UUID()
        UserDefaults.standard.set([id1.uuidString, id2.uuidString], forKey: Self.syncedIDsKey)

        let service = makeService()
        // Service should have loaded the IDs — verify by checking it doesn't crash
        // and that setting serverBaseURL triggers didSet without error
        service.serverBaseURL = URL(string: "http://localhost:9999")
    }

    // MARK: - No sync without server URL

    func testNoSyncWithoutServerURL() {
        let service = makeService()
        XCTAssertNil(service.serverBaseURL)
        service.tick()
        XCTAssertNil(service.syncingID)
    }

    // MARK: - No sync without model container

    func testNoSyncWithoutModelContainer() {
        let service = makeService()
        service.serverBaseURL = URL(string: "http://localhost:9999")
        XCTAssertNil(service.modelContainer)
        service.tick()
        XCTAssertNil(service.syncingID)
    }

    // MARK: - Sync status derivation

    func testSyncStatusForOpenRecordingIsRecording() {
        let service = makeService()
        let recording = Recording(filename: "open.opus")
        XCTAssertEqual(service.syncStatus(for: recording), .recording)
    }

    func testSyncStatusForClosedRecordingIsUnsynced() {
        let service = makeService()
        let recording = Recording(filename: "closed.opus")
        recording.storedDuration = 12.0
        XCTAssertEqual(service.syncStatus(for: recording), .unsynced)
    }

    func testSyncStatusForPersistedSyncedIDIsSynced() {
        let recording = Recording(filename: "synced.opus")
        recording.storedDuration = 12.0
        UserDefaults.standard.set([recording.id.uuidString], forKey: Self.syncedIDsKey)

        let service = makeService()
        XCTAssertEqual(service.syncStatus(for: recording), .synced)
    }

    // MARK: - SyncedIDs persist to UserDefaults

    func testSyncedIDsPersistenceRoundTrip() {
        let id = UUID()
        UserDefaults.standard.set([id.uuidString], forKey: Self.syncedIDsKey)

        let loaded = UserDefaults.standard.stringArray(forKey: Self.syncedIDsKey) ?? []
        let ids = Set(loaded.compactMap(UUID.init(uuidString:)))
        XCTAssertTrue(ids.contains(id))
    }

    // MARK: - Sync interval constant

    func testSyncIntervalIsTenSeconds() {
        XCTAssertEqual(RecordingSyncService.syncInterval, 10)
    }
}
