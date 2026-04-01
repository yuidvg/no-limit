//
//  ChunkUploadServiceTests.swift
//  NoliTests
//

import XCTest
@testable import Noli

@MainActor
final class ChunkUploadServiceTests: XCTestCase {

    private let testSampleRate: UInt32 = 16000

    override func tearDown() {
        try? FileManager.default.removeItem(at: ChunkAssembler.chunkDirectory)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeChunkFile(sessionID: UUID = UUID(), index: Int) -> ChunkFile {
        let dir = ChunkAssembler.chunkDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let filename = "chunk_\(sessionID.uuidString)_\(String(format: "%04d", index)).opus"
        let url = dir.appendingPathComponent(filename)

        // Write a minimal valid file so fileExists returns true
        let fakeFrame = Data(repeating: 0xAB, count: 20)
        let writer = try? OggOpusWriter(url: url, sampleRate: testSampleRate)
        try? writer?.writeFrames(Array(repeating: fakeFrame, count: 10))
        try? writer?.finalize()

        let now = Date()
        return ChunkFile(
            sessionID: sessionID,
            index: index,
            startDate: now,
            endDate: now.addingTimeInterval(60),
            fileURL: url,
            frameCount: 10,
            duration: 0.2
        )
    }

    private func makeService() -> ChunkUploadService {
        let service = ChunkUploadService()
        // No serverBaseURL — uploads won't attempt, but queueing/persistence works
        return service
    }

    // MARK: - Enqueue updates counts

    func testEnqueueUpdatesPendingCount() {
        let service = makeService()
        let sessionID = UUID()

        (0..<3).forEach { idx in
            let chunk = makeChunkFile(sessionID: sessionID, index: idx)
            service.enqueue(chunk, sampleRate: testSampleRate)
        }

        XCTAssertEqual(service.pendingCount, 3)
    }

    // MARK: - Persistence and recovery

    func testPersistedChunksRecoveredOnInit() {
        let sessionID = UUID()

        // First service: enqueue chunks
        let service1 = makeService()
        (0..<3).forEach { idx in
            let chunk = makeChunkFile(sessionID: sessionID, index: idx)
            service1.enqueue(chunk, sampleRate: testSampleRate)
        }
        XCTAssertEqual(service1.pendingCount, 3)

        // Second service: should recover from manifest
        let service2 = ChunkUploadService()
        XCTAssertEqual(service2.pendingCount, 3)
    }

    func testRecoveryFiltersOutMissingFiles() {
        let sessionID = UUID()
        let service1 = makeService()

        let chunk0 = makeChunkFile(sessionID: sessionID, index: 0)
        let chunk1 = makeChunkFile(sessionID: sessionID, index: 1)
        service1.enqueue(chunk0, sampleRate: testSampleRate)
        service1.enqueue(chunk1, sampleRate: testSampleRate)
        XCTAssertEqual(service1.pendingCount, 2)

        // Delete one chunk file
        try? FileManager.default.removeItem(at: chunk0.fileURL)

        // New service should only recover the surviving chunk
        let service2 = ChunkUploadService()
        XCTAssertEqual(service2.pendingCount, 1)
    }

    // MARK: - No upload without server

    func testNoUploadAttemptWithoutServerURL() {
        let service = makeService()
        XCTAssertNil(service.serverBaseURL)

        let chunk = makeChunkFile(index: 0)
        service.enqueue(chunk, sampleRate: testSampleRate)

        // Should be queued but not uploading
        XCTAssertEqual(service.pendingCount, 1)
        XCTAssertFalse(service.isUploading)
        XCTAssertEqual(service.uploadedCount, 0)
    }

    // MARK: - Pause and drain

    func testPausePreventsUpload() {
        let service = makeService()
        service.serverBaseURL = URL(string: "http://localhost:9999")
        service.pause()

        let chunk = makeChunkFile(index: 0)
        service.enqueue(chunk, sampleRate: testSampleRate)

        // Paused — should not start uploading
        XCTAssertFalse(service.isUploading)
        XCTAssertEqual(service.pendingCount, 1)
    }
}
