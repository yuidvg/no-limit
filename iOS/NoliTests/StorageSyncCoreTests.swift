//
//  StorageSyncCoreTests.swift
//  NoliTests
//
//  Pure-core tests for the multi-file storage sync protocol (fw 3.0.17–3.0.19).
//

import XCTest
@testable import Noli

final class StorageSyncCoreTests: XCTestCase {

    // MARK: - Helpers

    /// [size:1][frame bytes] TLV records packed into a zero-padded 440B block.
    private func makeBlock(frameSizes: [Int], seed: UInt8 = 1) -> (block: Data, frames: [Data]) {
        let frames = frameSizes.enumerated().map { index, size in
            Data(repeating: seed &+ UInt8(index), count: size)
        }
        let tlv = frames.reduce(Data()) { acc, frame in
            acc + Data([UInt8(frame.count)]) + frame
        }
        return (tlv + Data(repeating: 0, count: storageBlockSize - tlv.count), frames)
    }

    private func dataNotification(timestamp: UInt32, payload: Data) -> Data {
        Data([
            UInt8((timestamp >> 24) & 0xFF), UInt8((timestamp >> 16) & 0xFF),
            UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF)
        ]) + payload
    }

    private func listNotification(count: UInt8, entries: [(UInt32, UInt32)]) -> Data {
        entries.reduce(Data([count])) { acc, entry in
            let (timestamp, size) = entry
            return acc + Data([
                UInt8((timestamp >> 24) & 0xFF), UInt8((timestamp >> 16) & 0xFF),
                UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF),
                UInt8((size >> 24) & 0xFF), UInt8((size >> 16) & 0xFF),
                UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF)
            ])
        }
    }

    // MARK: - Command builder

    func testCommandLayoutIsBigEndian() {
        let command = StorageCommand.build(command: StorageCommand.readFile, fileIndex: 3, offset: 0x01020304)
        XCTAssertEqual([UInt8](command), [0x11, 3, 0x01, 0x02, 0x03, 0x04])
    }

    // MARK: - File list parsing

    func testParseEmptyList() {
        XCTAssertEqual(parseFileListNotification(Data([0x00])), .empty)
    }

    func testParseNotReady() {
        XCTAssertEqual(parseFileListNotification(Data([9])), .notReady)
    }

    func testParseUnknownStatusIsNotAList() {
        XCTAssertNil(parseFileListNotification(Data([100])))
        XCTAssertNil(parseFileListNotification(Data([6])))
    }

    func testParseListEntries() {
        let data = listNotification(count: 2, entries: [(1_700_000_100, 44_000), (1_700_000_500, 880)])
        XCTAssertEqual(
            parseFileListNotification(data),
            .entries([
                StorageFileEntry(timestamp: 1_700_000_100, sizeBytes: 44_000),
                StorageFileEntry(timestamp: 1_700_000_500, sizeBytes: 880)
            ])
        )
    }

    func testParseListClampsCountToPayload() {
        // Count byte claims 5 but only 1 entry is present (MTU clamp semantics)
        let data = listNotification(count: 5, entries: [(1_700_000_100, 440)])
        XCTAssertEqual(
            parseFileListNotification(data),
            .entries([StorageFileEntry(timestamp: 1_700_000_100, sizeBytes: 440)])
        )
    }

    func testParseListRejectsMalformedLength() {
        XCTAssertNil(parseFileListNotification(Data(repeating: 0, count: 6)))
    }

    // MARK: - nextSyncTarget

    func testNextTargetPicksOldestWithOriginalIndex() {
        let entries = [
            StorageFileEntry(timestamp: 1_700_000_500, sizeBytes: 440),
            StorageFileEntry(timestamp: 1_700_000_100, sizeBytes: 880)
        ]
        let target = nextSyncTarget(entries: entries, cursors: [:])
        XCTAssertEqual(target?.fileIndex, 1)
        XCTAssertEqual(target?.entry.timestamp, 1_700_000_100)
    }

    func testNextTargetSkipsFullySyncedFiles() {
        let entries = [
            StorageFileEntry(timestamp: 1_700_000_100, sizeBytes: 880),
            StorageFileEntry(timestamp: 1_700_000_500, sizeBytes: 440)
        ]
        let cursors: [UInt32: FileSyncCursor] = [
            1_700_000_100: FileSyncCursor(byteOffset: 880, frameOffset: 10)
        ]
        let target = nextSyncTarget(entries: entries, cursors: cursors)
        XCTAssertEqual(target?.fileIndex, 1)
    }

    func testNextTargetResumesFromCursor() {
        let entries = [StorageFileEntry(timestamp: 1_700_000_100, sizeBytes: 4400)]
        let cursors: [UInt32: FileSyncCursor] = [
            1_700_000_100: FileSyncCursor(byteOffset: 880, frameOffset: 10)
        ]
        let target = nextSyncTarget(entries: entries, cursors: cursors)
        XCTAssertEqual(target?.startOffset, 880)
        XCTAssertEqual(target?.startFrameOffset, 10)
    }

    func testNextTargetNeverCursorsTMPFiles() {
        let entries = [StorageFileEntry(timestamp: 0, sizeBytes: 880)]
        let cursors: [UInt32: FileSyncCursor] = [0: FileSyncCursor(byteOffset: 880, frameOffset: 10)]
        let target = nextSyncTarget(entries: entries, cursors: cursors)
        XCTAssertEqual(target?.startOffset, 0)
    }

    func testNextTargetHonorsExclusions() {
        let entries = [StorageFileEntry(timestamp: 1_700_000_100, sizeBytes: 880)]
        XCTAssertNil(nextSyncTarget(entries: entries, cursors: [:], excluding: [1_700_000_100]))
    }

    // MARK: - Block TLV parsing

    func testParseBlockExtractsFrames() {
        let (block, frames) = makeBlock(frameSizes: [80, 75, 82])
        XCTAssertEqual(parseStorageBlock(block), frames)
    }

    func testParseBlockDropsDanglingSizeByte() {
        // Record would cross the block end → dangling prefix, dropped
        let tlv = Data([3, 0xAA, 0xAB, 0xAC]) + Data(repeating: 0, count: storageBlockSize - 5) + Data([80])
        XCTAssertEqual(parseStorageBlock(tlv), [Data([0xAA, 0xAB, 0xAC])])
    }

    func testParseBlockSkipsZeroPadding() {
        let (block, frames) = makeBlock(frameSizes: [10])
        XCTAssertEqual(parseStorageBlock(block), frames)
    }

    // MARK: - Transfer reducer: data chunks

    func testChunksReassembleIntoBlocksAcrossNotifications() {
        // One 440B block split into MTU-sized chunks (182B audio each)
        let (block, frames) = makeBlock(frameSizes: [80, 80, 80, 80, 80])
        let chunks = stride(from: 0, to: block.count, by: 182).map { start in
            block.subdata(in: start..<min(start + 182, block.count))
        }
        let acc = chunks.reduce(TransferAccumulator.empty) { acc, chunk in
            reduceTransferPacket(acc, dataNotification(timestamp: 1_700_000_100, payload: chunk))
        }
        XCTAssertEqual(acc.completedBlocks, 1)
        XCTAssertEqual(acc.frameCount, 5)
        XCTAssertEqual(acc.pendingFrames, frames)
        XCTAssertEqual(acc.audioBytesReceived, UInt32(storageBlockSize))
        XCTAssertEqual(acc.pendingBlockBytes.count, 0)
        XCTAssertEqual(acc.headerTimestamp, 1_700_000_100)
    }

    func testPartialBlockIsHeldAsRemainder() {
        let (block, _) = makeBlock(frameSizes: [80])
        let partial = block.subdata(in: 0..<100)
        let acc = reduceTransferPacket(.empty, dataNotification(timestamp: 1, payload: partial))
        XCTAssertEqual(acc.completedBlocks, 0)
        XCTAssertEqual(acc.frameCount, 0)
        XCTAssertEqual(acc.pendingBlockBytes.count, 100)
    }

    func testFrameStraddlingChunkBoundaryIsReassembled() {
        let (block, frames) = makeBlock(frameSizes: [200, 200])
        let first = block.subdata(in: 0..<150)   // cuts mid-frame
        let second = block.subdata(in: 150..<block.count)
        let acc = [first, second].reduce(TransferAccumulator.empty) { acc, chunk in
            reduceTransferPacket(acc, dataNotification(timestamp: 1, payload: chunk))
        }
        XCTAssertEqual(acc.pendingFrames, frames)
    }

    // MARK: - Transfer reducer: status bytes

    func testTransferDoneFlushesAndCompletes() {
        let (block, frames) = makeBlock(frameSizes: [80, 80])
        let afterData = reduceTransferPacket(.empty, dataNotification(timestamp: 1, payload: block))
        let done = reduceTransferPacket(afterData, Data([100]))
        XCTAssertEqual(done.effects, [.flush(frames), .fileComplete])
        XCTAssertTrue(done.pendingFrames.isEmpty)
    }

    func testTransferDoneParsesTrailingPartialBlock() {
        // A short final block (defensive — file sizes are normally 440-multiples)
        let tail = Data([2, 0xAA, 0xAB])
        let afterData = reduceTransferPacket(.empty, dataNotification(timestamp: 1, payload: tail))
        XCTAssertEqual(afterData.pendingBlockBytes.count, 3)
        let done = reduceTransferPacket(afterData, Data([100]))
        XCTAssertEqual(done.effects, [.flush([Data([0xAA, 0xAB])]), .fileComplete])
        XCTAssertEqual(done.frameCount, 1)
    }

    func testStorageNotReadyEmitsRetry() {
        let acc = reduceTransferPacket(.empty, Data([9]))
        XCTAssertEqual(acc.effects, [.retryTransfer])
    }

    func testFileNotFoundAndIndexRangeEmitRefreshList() {
        XCTAssertEqual(reduceTransferPacket(.empty, Data([7])).effects, [.refreshList])
        XCTAssertEqual(reduceTransferPacket(.empty, Data([8])).effects, [.refreshList])
    }

    func testInvalidCommandIsTerminal() {
        let acc = reduceTransferPacket(.empty, Data([6]))
        XCTAssertEqual(acc.effects.count, 1)
        guard case .terminal(.error) = acc.effects[0] else {
            return XCTFail("Expected terminal error, got \(acc.effects)")
        }
    }

    func testAckIsANoOp() {
        let acc = reduceTransferPacket(.empty, Data([0]))
        XCTAssertEqual(acc.effects, [])
        XCTAssertEqual(acc, .empty)
    }

    func testUnknownShortPacketIsIgnored() {
        let acc = reduceTransferPacket(.empty, Data([1, 2, 3]))
        XCTAssertEqual(acc.effects, [])
    }

    // MARK: - Transfer reducer: flush & heartbeat cadence

    func testFlushThresholdEmitsFlushAndClearsPending() {
        let (block, _) = makeBlock(frameSizes: Array(repeating: 80, count: 5))
        // 100 blocks × 5 frames = 500 frames → flush fires exactly at the threshold
        let acc = (0..<100).reduce(TransferAccumulator.empty) { acc, _ in
            reduceTransferPacket(acc, dataNotification(timestamp: 1, payload: block))
        }
        let flushedCounts = acc.effects.compactMap { effect -> Int? in
            guard case .flush(let frames) = effect else { return nil }
            return frames.count
        }
        XCTAssertEqual(flushedCounts, [500])
        XCTAssertTrue(acc.pendingFrames.isEmpty)
        XCTAssertEqual(acc.frameCount, 500)
    }

    func testHeartbeatEveryEightyBlocks() {
        let (block, _) = makeBlock(frameSizes: [80])
        let accs = (0..<80).reduce(into: [TransferAccumulator.empty]) { accs, _ in
            accs.append(reduceTransferPacket(accs.last!, dataNotification(timestamp: 1, payload: block)))
        }
        let heartbeats = accs.flatMap(\.effects).filter { $0 == .sendHeartbeat }
        XCTAssertEqual(heartbeats.count, 1)
        XCTAssertEqual(accs.last?.heartbeatCounter, 0)
    }

    func testSegmentBoundaryEmitsMaterialize() {
        // 15,000 frames @ 5/block = 3,000 blocks → one materializeSegment
        let (block, _) = makeBlock(frameSizes: Array(repeating: 80, count: 5))
        let accs = (0..<3000).reduce(into: [TransferAccumulator.empty]) { accs, _ in
            accs.append(reduceTransferPacket(accs.last!, dataNotification(timestamp: 1, payload: block)))
        }
        let materializations = accs.flatMap(\.effects).filter { $0 == .materializeSegment }
        XCTAssertEqual(materializations.count, 1)
    }
}
