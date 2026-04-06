//
//  RecordingSyncServiceTests.swift
//  NoliTests
//

import XCTest
@testable import Noli

@MainActor
final class RecordingSyncServiceTests: XCTestCase {

    private let testSampleRate: UInt32 = 8000

    private static let manifestDirectory: URL =
        FileManager.default.temporaryDirectory.appendingPathComponent("recording-sync")

    override func tearDown() {
        try? FileManager.default.removeItem(at: Self.manifestDirectory)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeRecordingFile(filename: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(filename)
        // Write minimal content so fileExists returns true
        try? Data(repeating: 0xAB, count: 20).write(to: url)
        return url
    }

    private func makeService() -> RecordingSyncService {
        RecordingSyncService()
    }

    // MARK: - Sync enqueues and updates counts

    func testSyncUpdatesPendingCount() {
        let service = makeService()

        // Create fake recording files
        let filenames = (0..<3).map { "TestRecording_\($0).opus" }
        let urls = filenames.map(makeRecordingFile)

        filenames.forEach { filename in
            let recording = Recording(filename: filename)
            recording.storedDuration = 30.0
            service.sync(recording, sessionID: UUID(), sampleRate: testSampleRate)
        }

        XCTAssertEqual(service.pendingCount, 3)

        // Cleanup
        urls.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    // MARK: - No sync without server

    func testNoSyncAttemptWithoutServerURL() {
        let service = makeService()
        XCTAssertNil(service.serverBaseURL)

        let filename = "TestRecording_nosync.opus"
        let url = makeRecordingFile(filename: filename)
        let recording = Recording(filename: filename)
        recording.storedDuration = 10.0
        service.sync(recording, sessionID: UUID(), sampleRate: testSampleRate)

        XCTAssertEqual(service.pendingCount, 1)
        XCTAssertFalse(service.isSyncing)
        XCTAssertEqual(service.syncedCount, 0)

        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Pause prevents sync

    func testPausePreventsSyncing() {
        let service = makeService()
        service.serverBaseURL = URL(string: "http://localhost:9999")
        service.pause()

        let filename = "TestRecording_paused.opus"
        let url = makeRecordingFile(filename: filename)
        let recording = Recording(filename: filename)
        recording.storedDuration = 10.0
        service.sync(recording, sessionID: UUID(), sampleRate: testSampleRate)

        XCTAssertFalse(service.isSyncing)
        XCTAssertEqual(service.pendingCount, 1)

        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Zero duration recordings are not enqueued

    func testZeroDurationRecordingNotEnqueued() {
        let service = makeService()

        let filename = "TestRecording_zero.opus"
        let url = makeRecordingFile(filename: filename)
        let recording = Recording(filename: filename)
        recording.storedDuration = 0
        service.sync(recording, sessionID: UUID(), sampleRate: testSampleRate)

        XCTAssertEqual(service.pendingCount, 0)

        try? FileManager.default.removeItem(at: url)
    }
}
