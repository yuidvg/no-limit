//
//  ChunkAssemblerTests.swift
//  NoliTests
//

import XCTest
@testable import Noli

@MainActor
final class ChunkAssemblerTests: XCTestCase {

    private let testSampleRate: UInt32 = 16000
    private let fakeFrame = Data(repeating: 0xAB, count: 20)

    private func makeAssembler(sessionID: UUID = UUID()) -> (ChunkAssembler, UUID) {
        let assembler = ChunkAssembler(sessionID: sessionID, sampleRate: testSampleRate)
        return (assembler, sessionID)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: ChunkAssembler.chunkDirectory)
        try await super.tearDown()
    }

    // MARK: - Accumulation & Flush at 3000 frames

    func testFlushesAtTargetFrameCount() throws {
        let sid = UUID()
        let (assembler, _) = makeAssembler(sessionID: sid)
        let chunkExpectation = expectation(description: "onChunkReady called")
        var receivedChunk: ChunkFile?

        assembler.onChunkReady = { chunk in
            receivedChunk = chunk
            chunkExpectation.fulfill()
        }

        let batchSize = 100
        let totalBatches = ChunkAssembler.targetFrameCount / batchSize
        let startDate = Date(timeIntervalSince1970: 1000)

        (0..<totalBatches).forEach { batchIndex in
            let batch = Array(repeating: fakeFrame, count: batchSize)
            let batchDate = startDate.addingTimeInterval(Double(batchIndex) * 2.0)
            assembler.appendFrames(batch, receivedAt: batchDate)
        }

        waitForExpectations(timeout: 5)

        let chunk = try XCTUnwrap(receivedChunk)
        XCTAssertEqual(chunk.sessionID, sid)
        XCTAssertEqual(chunk.index, 0)
        XCTAssertEqual(chunk.frameCount, ChunkAssembler.targetFrameCount)
        XCTAssertEqual(chunk.startDate, startDate)
        XCTAssertEqual(chunk.duration, 60.0, accuracy: 0.1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: chunk.fileURL.path))
        XCTAssertEqual(assembler.pendingFrameCount, 0)
    }

    // MARK: - Partial flush via flushRemaining

    func testFlushRemainingProducesPartialChunk() throws {
        let (assembler, _) = makeAssembler()
        let chunkExpectation = expectation(description: "onChunkReady called")
        var receivedChunk: ChunkFile?

        assembler.onChunkReady = { chunk in
            receivedChunk = chunk
            chunkExpectation.fulfill()
        }

        let partialCount = 500
        let batch = Array(repeating: fakeFrame, count: partialCount)
        let now = Date(timeIntervalSince1970: 2000)

        assembler.appendFrames(batch, receivedAt: now)
        XCTAssertEqual(assembler.pendingFrameCount, partialCount)

        let endDate = now.addingTimeInterval(10)
        assembler.flushRemaining(endDate: endDate)

        waitForExpectations(timeout: 5)

        let chunk = try XCTUnwrap(receivedChunk)
        XCTAssertEqual(chunk.index, 0)
        XCTAssertEqual(chunk.frameCount, partialCount)
        XCTAssertEqual(chunk.startDate, now)
        XCTAssertEqual(chunk.endDate, endDate)
        XCTAssertTrue(FileManager.default.fileExists(atPath: chunk.fileURL.path))
        XCTAssertEqual(assembler.pendingFrameCount, 0)
    }

    // MARK: - No flush when empty

    func testFlushRemainingDoesNothingWhenEmpty() {
        let (assembler, _) = makeAssembler()
        var callbackCalled = false
        assembler.onChunkReady = { _ in callbackCalled = true }

        assembler.flushRemaining(endDate: Date())

        XCTAssertFalse(callbackCalled)
    }

    // MARK: - Below threshold does not flush

    func testDoesNotFlushBelowThreshold() {
        let (assembler, _) = makeAssembler()
        var callbackCalled = false
        assembler.onChunkReady = { _ in callbackCalled = true }

        let batch = Array(repeating: fakeFrame, count: ChunkAssembler.targetFrameCount - 1)
        assembler.appendFrames(batch, receivedAt: Date())

        XCTAssertFalse(callbackCalled)
        XCTAssertEqual(assembler.pendingFrameCount, ChunkAssembler.targetFrameCount - 1)
    }

    // MARK: - Chunk index increments

    func testChunkIndexIncrements() {
        let (assembler, _) = makeAssembler()
        var chunks: [ChunkFile] = []
        let chunkExpectation = expectation(description: "two chunks")
        chunkExpectation.expectedFulfillmentCount = 2

        assembler.onChunkReady = { chunk in
            chunks.append(chunk)
            chunkExpectation.fulfill()
        }

        // Feed in batches of 100 (like the real BLE pipeline) to cross threshold twice
        let batchSize = 100
        let totalBatches = (ChunkAssembler.targetFrameCount * 2) / batchSize
        (0..<totalBatches).forEach { batchIndex in
            let batch = Array(repeating: fakeFrame, count: batchSize)
            assembler.appendFrames(batch, receivedAt: Date(timeIntervalSince1970: Double(batchIndex)))
        }

        waitForExpectations(timeout: 5)

        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].index, 0)
        XCTAssertEqual(chunks[1].index, 1)
    }

    // MARK: - Chunk file is valid Ogg/Opus

    func testChunkFileStartsWithOggMagic() throws {
        let (assembler, _) = makeAssembler()
        let chunkExpectation = expectation(description: "chunk ready")
        var receivedChunk: ChunkFile?

        assembler.onChunkReady = { chunk in
            receivedChunk = chunk
            chunkExpectation.fulfill()
        }

        let batch = Array(repeating: fakeFrame, count: 100)
        assembler.appendFrames(batch, receivedAt: Date())
        assembler.flushRemaining(endDate: Date())

        waitForExpectations(timeout: 5)

        let chunk = try XCTUnwrap(receivedChunk)
        let data = try Data(contentsOf: chunk.fileURL)
        let magic = String(data: data.prefix(4), encoding: .ascii)
        XCTAssertEqual(magic, "OggS")
    }
}
