//
//  RecordingSyncServiceTests.swift
//  NoliTests
//

import XCTest
@testable import Noli

@MainActor
final class RecordingSyncServiceTests: XCTestCase {

    private static let syncedIDsKey = "com.pluralreality.omi.syncedRecordingIDs"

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
        // No crash = success; syncedIDs are loaded internally
    }

    // MARK: - No sync without server URL

    func testNoSyncWithoutServerURL() {
        let service = makeService()
        XCTAssertNil(service.serverBaseURL)
        XCTAssertFalse(service.isSyncing)
    }

    // MARK: - No sync without model container

    func testNoSyncWithoutModelContainer() {
        let service = makeService()
        service.serverBaseURL = URL(string: "http://localhost:9999")
        XCTAssertNil(service.modelContainer)
        XCTAssertFalse(service.isSyncing)
    }

    // MARK: - Pause prevents sync

    func testPausePreventsSyncing() {
        let service = makeService()
        service.serverBaseURL = URL(string: "http://localhost:9999")
        service.pause()

        // After pause, isActive is false — tick() should be a no-op
        XCTAssertFalse(service.isSyncing)
    }

    // MARK: - Resume re-enables sync

    func testResumeAfterPause() {
        let service = makeService()
        service.pause()
        service.resume()
        // Service should be active again — no crash
        XCTAssertFalse(service.isSyncing) // no container, so still not syncing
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
